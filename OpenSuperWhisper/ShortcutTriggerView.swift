import KeyboardShortcuts
import SwiftUI

/// A large radio button with a picture, for a few mutually exclusive choices.
struct ChoiceCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .frame(height: 28)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                Text(title)
                    .fontWeight(.medium)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(Color.primary.opacity(isSelected ? 0.08 : 0.03), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.1),
                                  lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// What starts a recording. The stored settings are the two hotkey values: when
/// both are empty, the key combination is used.
enum RecordingTrigger: CaseIterable, Identifiable {
    case keyCombination, modifier, mouse

    var id: Self { self }

    init(modifier: ModifierKey, mouse: MouseButton) {
        if mouse != .none { self = .mouse }
        else if modifier != .none { self = .modifier }
        else { self = .keyCombination }
    }

    var title: String {
        switch self {
        case .keyCombination: return "Key Combination"
        case .modifier: return "Modifier Key"
        case .mouse: return "Mouse Button"
        }
    }

    var subtitle: String {
        switch self {
        case .keyCombination: return "Two or more keys"
        case .modifier: return "A single key, such as ⌘ or ⌥"
        case .mouse: return "The middle or a side button"
        }
    }

    var icon: String {
        switch self {
        case .keyCombination: return "keyboard"
        case .modifier: return "option"
        case .mouse: return "computermouse"
        }
    }

    /// Key codes to highlight for a combination. Modifiers work on both sides of
    /// the keyboard; the left one is shown.
    static func keyCodes(for shortcut: KeyboardShortcuts.Shortcut?) -> Set<UInt16> {
        guard let shortcut else { return [] }
        var codes = Set<UInt16>()
        if let code = UInt16(exactly: shortcut.carbonKeyCode) { codes.insert(code) }
        for key in [ModifierKey.leftCommand, .leftOption, .leftShift, .leftControl]
        where shortcut.modifiers.contains(key.modifierFlag) {
            codes.insert(key.keyCode)
        }
        return codes
    }

    static func usageHint(holdToRecord: Bool, holdOnly: Bool) -> String {
        if holdToRecord && holdOnly { return "Hold while you speak, release to stop." }
        if holdToRecord { return "Press to start and press again to stop, or hold while you speak." }
        return "Press to start, press again to stop."
    }
}

/// A mouse seen from above with the chosen button highlighted.
struct MousePreview: View {
    let button: MouseButton

    private func part(_ isOn: Bool, radius: CGFloat = 3) -> some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(isOn ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(isOn ? Color.accentColor : Color.primary.opacity(0.2), lineWidth: 1)
            }
    }

    var body: some View {
        ZStack {
            Capsule(style: .circular)
                .fill(Color.primary.opacity(0.04))
                .overlay { Capsule(style: .circular).strokeBorder(Color.primary.opacity(0.2), lineWidth: 1) }
                .frame(width: 84, height: 136)
            Rectangle().fill(Color.primary.opacity(0.15))
                .frame(width: 1, height: 48).offset(y: -40)
            part(button == .middle, radius: 6).frame(width: 14, height: 30).offset(y: -36)
            part(button == .button6).frame(width: 14, height: 10).offset(y: -10)
            part(button == .button5).frame(width: 9, height: 24).offset(x: -42, y: -16)
            part(button == .button4).frame(width: 9, height: 24).offset(x: -42, y: 12)
        }
        .frame(height: 148)
        .animation(.easeInOut(duration: 0.2), value: button)
        .accessibilityHidden(true)
    }
}

/// Lets the user pick the trigger and shows where it is on the keyboard or mouse.
struct ShortcutTriggerView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject var permissions: PermissionsManager
    @State private var shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecord)
    private let layout = KeyboardLayoutProvider.shared.resolveInfo()

    private var trigger: RecordingTrigger {
        RecordingTrigger(modifier: viewModel.modifierOnlyHotkey, mouse: viewModel.mouseButtonHotkey)
    }

    private func select(_ newTrigger: RecordingTrigger) {
        guard newTrigger != trigger else { return }
        switch newTrigger {
        case .keyCombination:
            viewModel.mouseButtonHotkey = .none
            viewModel.modifierOnlyHotkey = .none
        case .modifier:
            viewModel.mouseButtonHotkey = .none
            viewModel.modifierOnlyHotkey =
                ModifierKey(rawValue: AppPreferences.shared.lastModifierOnlyHotkey) ?? .leftCommand
        case .mouse:
            viewModel.modifierOnlyHotkey = .none
            viewModel.mouseButtonHotkey =
                MouseButton(rawValue: AppPreferences.shared.lastMouseButtonHotkey) ?? .middle
        }
    }

    var body: some View {
        Section("Recording Trigger") {
            HStack(spacing: 10) {
                ForEach(RecordingTrigger.allCases) { item in
                    ChoiceCard(title: item.title, subtitle: item.subtitle, icon: item.icon,
                               isSelected: item == trigger) { select(item) }
                }
            }
            .padding(.vertical, 4)
        }

        Section {
            preview
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)

            switch trigger {
            case .keyCombination:
                LabeledContent("Shortcut") {
                    KeyboardShortcuts.Recorder(for: .toggleRecord) { shortcut = $0 }
                }
                if shortcut == nil {
                    Label("No shortcut is set. Click the field and press the keys to start recording with.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            case .modifier:
                Picker("Key", selection: $viewModel.modifierOnlyHotkey) {
                    ForEach(ModifierKey.allCases.filter { $0 != .none }) { Text($0.displayName).tag($0) }
                }
                permissionWarning(
                    "Input Monitoring permission is required to detect a single modifier key. Only ⌘, ⌥, ⇧, ⌃ and Fn are monitored, never regular keystrokes.",
                    isGranted: permissions.isInputMonitoringPermissionGranted
                ) { permissions.requestInputMonitoringPermissionOrOpenSystemPreferences() }
            case .mouse:
                Picker("Button", selection: $viewModel.mouseButtonHotkey) {
                    ForEach(MouseButton.allCases.filter { $0 != .none }) { Text($0.displayName).tag($0) }
                }
                permissionWarning(
                    "Accessibility permission is required to detect the button globally. Only the selected button is intercepted, no other clicks or keystrokes.",
                    isGranted: permissions.isAccessibilityPermissionGranted
                ) { permissions.requestAccessibilityPermissionOrOpenSystemPreferences() }
            }
        } footer: {
            if trigger != .keyCombination || shortcut != nil {
                Text(RecordingTrigger.usageHint(holdToRecord: viewModel.holdToRecord,
                                                holdOnly: viewModel.strictHoldToRecord))
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch trigger {
        case .mouse:
            MousePreview(button: viewModel.mouseButtonHotkey)
        case .keyCombination, .modifier:
            if let layout {
                KeyboardPreview(
                    highlighted: trigger == .modifier
                        ? [viewModel.modifierOnlyHotkey.keyCode] : RecordingTrigger.keyCodes(for: shortcut),
                    layoutInfo: layout,
                    width: 400,
                    onSelectModifier: trigger == .modifier ? { viewModel.modifierOnlyHotkey = $0 } : nil
                )
                .frame(width: 400)
                // The picker below offers the same choice to VoiceOver.
                .accessibilityHidden(true)
            }
        }
    }

    /// Without the permission the app listens for the key combination instead.
    private var fallbackNote: String {
        shortcut.map { " Until then, \($0.description) starts recording." } ?? ""
    }

    @ViewBuilder
    private func permissionWarning(_ message: String, isGranted: Bool, grant: @escaping () -> Void) -> some View {
        if permissions.hasCompletedInitialCheck && !isGranted {
            HStack(spacing: 12) {
                Label(message + fallbackNote, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Grant…", action: grant)
            }
        }
    }
}
