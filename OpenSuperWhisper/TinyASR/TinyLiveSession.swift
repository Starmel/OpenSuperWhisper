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

/// Never simulate keystrokes or manipulate the clipboard for a partial result.
/// Only write into the original focused field at the expected caret position.
@MainActor
final class TinyTypingTarget {
    private let element: AXUIElement
    private let pid: pid_t
    private var position: CFIndex

    private static func selection(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    init?() {
        guard let element = FocusUtils.getFocusedElement(),
              let range = Self.selection(element), range.location >= 0, range.length == 0 else { return nil }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        var pid: pid_t = 0
        guard subrole as? String != kAXSecureTextFieldSubrole,
              AXUIElementGetPid(element, &pid) == .success,
              pid == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        self.element = element
        self.position = range.location
        self.pid = pid
    }

    var isCurrent: Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = FocusUtils.getFocusedElement(), CFEqual(current, element),
              let range = Self.selection(element) else { return false }
        return range.location == position && range.length == 0
    }

    var writable: Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    func append(_ text: String) -> Bool {
        guard isCurrent, AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString,
                                                     text as CFString) == .success else { return false }
        position += text.utf16.count
        return true
    }
}

@MainActor
final class TinyLiveOutput {
    private let write: (String) -> Bool
    private(set) var inserted = ""
    private(set) var stopped = false

    init(write: @escaping (String) -> Bool) { self.write = write }

    func append(_ delta: String) {
        guard !stopped, !delta.isEmpty else { return }
        guard write(delta) else { stopped = true; return }
        inserted += delta
    }

    func complete(_ text: String) {
        guard text.hasPrefix(inserted) else { stopped = true; return }
        append(String(text.dropFirst(inserted.count)))
    }
}
