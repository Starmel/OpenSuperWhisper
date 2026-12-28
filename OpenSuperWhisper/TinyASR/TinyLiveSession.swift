import AppKit
import ApplicationServices

enum TinyDictationMode: String, CaseIterable {
    case standard, preview, typing

    static let key = "tinyDictationMode"
    static var current: Self {
        guard AppPreferences.shared.selectedEngine == "tinyasr" else { return .standard }
        return UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .typing
    }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .preview: return "Live Preview"
        case .typing: return "Live Typing"
        }
    }
}

/// A dedicated child keeps microphone sessions independent of the file queue.
/// The recorder hands off PCM without waiting for inference or UI updates.
final class TinyLiveSession {
    private let continuation: AsyncThrowingStream<[Float], Error>.Continuation
    private let task: Task<String, Error>

    init(mode: TinyDictationMode, settings: Settings = Settings(), directory: URL = TinyCatalog.directory,
         update: @escaping @MainActor (String, String) -> Void) {
        let (blocks, continuation) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        self.continuation = continuation
        task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let packs = TinyCatalog.installed(in: directory)
            guard !packs.isEmpty else { throw TinyFailure("Download a language first.") }
            let worker = try TinyWorker(directory: directory, packs: packs)
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try worker.begin(mode.rawValue, settings: settings)
                var lastPartial = ""
                for try await block in blocks {
                    try Task.checkCancellation()
                    let reply = try worker.stream(block)
                    guard !reply.committed.isEmpty || lastPartial != reply.partial else { continue }
                    lastPartial = reply.partial
                    try Task.checkCancellation()
                    await update(reply.committed, reply.partial)
                }
                try Task.checkCancellation()
                let result = try worker.stream([])
                try Task.checkCancellation()
                if mode == .preview, settings.useAsianAutocorrect,
                   Settings.asianLanguages.contains(String(result.language.prefix(2))) {
                    return AutocorrectWrapper.format(result.committed)
                }
                return result.committed
            } onCancel: { worker.stop() }
        }
    }

    func push(_ block: [Float]) {
        guard !block.isEmpty else { return }
        if case .dropped = continuation.yield(block) {
            continuation.finish(throwing: TinyFailure("Live transcription fell behind."))
        }
    }

    func finish() async throws -> String {
        continuation.finish()
        return try await task.value
    }

    func cancel() {
        task.cancel()
        continuation.finish()
    }

    deinit { cancel() }
}

/// Some editors expose a window or web area but no selected text range.
/// Capture the best available target and use the same Cmd-V path as Standard.
@MainActor
final class TinyTypingTarget {
    private let pid: pid_t
    private let window: AXUIElement?
    private let field: AXUIElement?
    private var caret: CFIndex?

    private static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func selection(_ element: AXUIElement?) -> CFRange? {
        var value: CFTypeRef?
        guard let element,
              AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        return range
    }

    private static func secure(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
        return value as? String == kAXSecureTextFieldSubrole
    }

    init?() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let element = FocusUtils.getFocusedElement()
        guard !Self.secure(element) else { return nil }
        let range = Self.selection(element)
        self.pid = pid
        self.window = Self.focusedWindow(pid)
        // Herdr renders a terminal grid. Its accessibility cells and cursor
        // offsets are not a persistent editable field or UTF-16 text positions.
        let terminal = app.bundleIdentifier == "dev.herdr.app"
        self.field = terminal ? nil : element
        self.caret = !terminal && range?.length == 0 ? range?.location : nil
    }

    var isCurrent: Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        if let window {
            guard let current = Self.focusedWindow(pid), CFEqual(current, window) else { return false }
        }
        let current = FocusUtils.getFocusedElement()
        guard !Self.secure(current) else { return false }
        if let field, let current, !CFEqual(current, field) { return false }
        if let caret, let selection = Self.selection(current) {
            return selection.location == caret && selection.length == 0
        }
        return true
    }

    func didPaste(_ text: String) {
        if let caret { self.caret = caret + text.utf16.count }
    }
}

@MainActor
final class TinyLiveOutput {
    private let write: (String) -> Bool
    private let ready: () -> Bool
    private var pending = ""
    private(set) var inserted = ""
    private(set) var stopped = false

    init(ready: @escaping () -> Bool = { true }, write: @escaping (String) -> Bool) {
        self.ready = ready
        self.write = write
    }

    func append(_ delta: String) {
        guard !stopped else { return }
        pending += delta
        guard !pending.isEmpty, ready() else { return }
        flush()
    }

    func complete(_ text: String) {
        guard !stopped, text.hasPrefix(inserted) else { stopped = true; return }
        pending = String(text.dropFirst(inserted.count))
        if !pending.isEmpty { flush() }
    }

    private func flush() {
        guard write(pending) else { stopped = true; return }
        inserted += pending
        pending = ""
    }
}
