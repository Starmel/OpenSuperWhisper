import Foundation
import AVFoundation

protocol TranscriptionEngine: AnyObject {
    var isModelLoaded: Bool { get }
    var engineName: String { get }
    
    func initialize() async throws
    func transcribeAudio(url: URL, settings: Settings) async throws -> String
    func cancelTranscription()
    func getSupportedLanguages() -> [String]
}


protocol SampleTranscribing: TranscriptionEngine {
    func transcribeSamples(_ samples: [Float], settings: Settings) async throws -> String
}

protocol ReportingProgress: AnyObject {
    var onProgressUpdate: ((Float) -> Void)? { get set }
}

extension WhisperEngine: ReportingProgress {}
extension FluidAudioEngine: ReportingProgress {}
