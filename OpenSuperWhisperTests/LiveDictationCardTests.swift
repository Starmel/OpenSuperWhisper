import XCTest
@testable import OpenSuperWhisper

@MainActor
final class LiveDictationCardTests: XCTestCase {
    private func makeViewModel() -> ContentViewModel {
        let viewModel = ContentViewModel(fetchPage: { _, _, _ in [] })
        viewModel.state = .recording
        viewModel.isLiveDictation = true
        viewModel.liveText = "one two"
        return viewModel
    }

    func testCancellingRemovesTheTemporaryCard() {
        let viewModel = makeViewModel()
        viewModel.cancelRecording()
        XCTAssertFalse(viewModel.isLiveDictation)
        XCTAssertEqual(viewModel.liveText, "")
        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertTrue(viewModel.recordings.isEmpty)
    }

    func testFinishingDictationCannotBeCancelled() {
        let viewModel = makeViewModel()
        viewModel.state = .decoding
        viewModel.cancelRecording()
        XCTAssertTrue(viewModel.isLiveDictation)
        XCTAssertEqual(viewModel.state, .decoding)
    }

    func testSavedRecordingReplacesTheTemporaryCardOnce() {
        let viewModel = makeViewModel()
        let id = UUID()
        let recording = Recording(id: id, timestamp: Date(), fileName: Recording.fileName(for: id),
                                  transcription: "One, two.", duration: 2, status: .completed,
                                  progress: 1, sourceFileURL: nil)
        viewModel.showSavedRecording(recording)
        viewModel.showSavedRecording(recording)
        XCTAssertFalse(viewModel.isLiveDictation)
        XCTAssertEqual(viewModel.recordings.map(\.id), [id])
    }
}
