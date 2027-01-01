import Foundation

@propertyWrapper
struct UserDefault<T> {
    let key: String
    let defaultValue: T
    
    var wrappedValue: T {
        get { UserDefaults.standard.object(forKey: key) as? T ?? defaultValue }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

@propertyWrapper
struct OptionalUserDefault<T> {
    let key: String
    
    var wrappedValue: T? {
        get { UserDefaults.standard.object(forKey: key) as? T }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

final class AppPreferences {
    static let shared = AppPreferences()
    private init() {
        migrateOldPreferences()
    }
    
    private func migrateOldPreferences() {
        if let oldPath = UserDefaults.standard.string(forKey: "selectedModelPath"),
           UserDefaults.standard.string(forKey: "selectedWhisperModelPath") == nil {
            UserDefaults.standard.set(oldPath, forKey: "selectedWhisperModelPath")
        }
    }
    
    // Engine settings
    @UserDefault(key: "selectedEngine", defaultValue: "whisper")
    var selectedEngine: String
    
    // Model settings
    var selectedModelPath: String? {
        get {
            if selectedEngine == "whisper" {
                return selectedWhisperModelPath
            }
            return nil
        }
        set {
            if selectedEngine == "whisper" {
                selectedWhisperModelPath = newValue
            }
        }
    }
    
    @OptionalUserDefault(key: "selectedWhisperModelPath")
    var selectedWhisperModelPath: String?
    
    @UserDefault(key: "fluidAudioModelVersion", defaultValue: "v3")
    var fluidAudioModelVersion: String
    
    @UserDefault(key: "qwen3Variant", defaultValue: "f32")
    var qwen3Variant: String
    
    @UserDefault(key: "whisperLanguage", defaultValue: "en")
    var whisperLanguage: String
    
    @UserDefault(key: "tinyLanguage", defaultValue: "auto")
    var tinyLanguage: String

    @UserDefault(key: "tinyVariants", defaultValue: [String]())
    var tinyVariants: [String]

    var transcriptionLanguage: String {
        get { selectedEngine == "tinyasr" ? tinyLanguage : whisperLanguage }
        set {
            guard selectedEngine == "tinyasr" else { whisperLanguage = newValue; return }
            selectTinyLanguage(newValue)
        }
    }

    /// Selects a tinyASR language whichever engine is active, and remembers it
    /// as the preferred variant for auto-detection.
    func selectTinyLanguage(_ code: String) {
        tinyLanguage = code
        guard code != "auto" else { return }
        func base(_ code: String) -> Substring? { code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first }
        tinyVariants = [code] + tinyVariants.filter { base($0) != base(code) }
    }

    // Transcription settings
    @UserDefault(key: "suppressBlankAudio", defaultValue: true)
    var suppressBlankAudio: Bool
    
    @UserDefault(key: "showTimestamps", defaultValue: false)
    var showTimestamps: Bool
    
    @UserDefault(key: "temperature", defaultValue: 0.0)
    var temperature: Double
    
    @UserDefault(key: "noSpeechThreshold", defaultValue: 0.6)
    var noSpeechThreshold: Double

    @UserDefault(key: "vadThreshold", defaultValue: 0.5)
    var vadThreshold: Double
    
    @UserDefault(key: "initialPrompt", defaultValue: "")
    var initialPrompt: String
    
    @UserDefault(key: "useBeamSearch", defaultValue: false)
    var useBeamSearch: Bool
    
    @UserDefault(key: "beamSize", defaultValue: 5)
    var beamSize: Int
    
    @UserDefault(key: "playSoundOnRecordStart", defaultValue: false)
    var playSoundOnRecordStart: Bool
    
    @UserDefault(key: "hasCompletedOnboarding", defaultValue: false)
    var hasCompletedOnboarding: Bool
    
    @UserDefault(key: "useAsianAutocorrect", defaultValue: true)
    var useAsianAutocorrect: Bool
    
    @OptionalUserDefault(key: "selectedMicrophoneData")
    var selectedMicrophoneData: Data?
    
    /// Input channel (0-based) chosen per audio device, for multichannel
    /// interfaces. No entry means "mix all channels".
    private static let inputChannelsKey = "inputChannelByDevice"

    func inputChannel(forDevice deviceID: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: Self.inputChannelsKey) as? [String: Int])?[deviceID]
    }

    func setInputChannel(_ channel: Int?, forDevice deviceID: String) {
        var channels = (UserDefaults.standard.dictionary(forKey: Self.inputChannelsKey) as? [String: Int]) ?? [:]
        channels[deviceID] = channel
        UserDefaults.standard.set(channels, forKey: Self.inputChannelsKey)
    }

    @UserDefault(key: "modifierOnlyHotkey", defaultValue: "none")
    var modifierOnlyHotkey: String
    
    /// Last non-none modifier key, used to restore the user's choice
    /// when switching back to Single Modifier Key mode.
    @UserDefault(key: "lastModifierOnlyHotkey", defaultValue: "leftCommand")
    var lastModifierOnlyHotkey: String

    /// The same for Mouse Button mode.
    @UserDefault(key: "lastMouseButtonHotkey", defaultValue: "middle")
    var lastMouseButtonHotkey: String
    
    @UserDefault(key: "mouseButtonHotkey", defaultValue: "none")
    var mouseButtonHotkey: String


    @UserDefault(key: "holdToRecord", defaultValue: true)
    var holdToRecord: Bool

    /// Opt-in on top of Hold to Record: a short tap no longer latches the
    /// recording on; releasing the trigger always stops it.
    @UserDefault(key: "strictHoldToRecord", defaultValue: false)
    var strictHoldToRecord: Bool
    
    @UserDefault(key: "addSpaceAfterSentence", defaultValue: true)
    var addSpaceAfterSentence: Bool

    // Clipboard settings
    @UserDefault(key: "autoCopyToClipboard", defaultValue: false)
    var autoCopyToClipboard: Bool

    @UserDefault(key: "autoPasteTranscription", defaultValue: true)
    var autoPasteTranscription: Bool

    @UserDefault(key: "escCancelWithoutConfirmation", defaultValue: false)
    var escCancelWithoutConfirmation: Bool

    @UserDefault(key: "startHiddenInMenuBar", defaultValue: false)
    var startHiddenInMenuBar: Bool

    /// When off, the audio of a dictation or imported file is deleted once it
    /// is transcribed; only the text stays in history.
    @UserDefault(key: "keepAudioRecordings", defaultValue: true)
    var keepAudioRecordings: Bool

    /// Minutes of inactivity after which the model is released from memory.
    /// 0 = keep it loaded. Default: one hour.
    @UserDefault(key: "modelUnloadAfterMinutes", defaultValue: 60)
    var modelUnloadAfterMinutes: Int

    @UserDefault(key: "autoDeleteRecordingsEnabled", defaultValue: false)
    var autoDeleteRecordingsEnabled: Bool

    @UserDefault(key: "autoDeleteRecordingsAfterDays", defaultValue: 30)
    var autoDeleteRecordingsAfterDays: Int
}
