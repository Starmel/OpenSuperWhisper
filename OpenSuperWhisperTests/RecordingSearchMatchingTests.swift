import GRDB
import XCTest
@testable import OpenSuperWhisper

@MainActor
final class RecordingSearchMatchingTests: XCTestCase {
    private func makeStore(_ texts: [String]) async throws -> RecordingStore {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        for (index, text) in texts.enumerated() {
            let id = UUID()
            try await store.addRecordingSync(Recording(
                id: id, timestamp: Date(timeIntervalSince1970: Double(index)),
                fileName: Recording.fileName(for: id), transcription: text, duration: 1,
                status: .completed, progress: 1, sourceFileURL: nil
            ))
        }
        return store
    }

    func testCyrillicSearchIgnoresCase() async throws {
        let store = try await makeStore(["Привет, мир", "Hello world"])
        let found = try await store.searchRecordingsAsync(query: "привет")
        XCTAssertEqual(found.map(\.transcription), ["Привет, мир"])
        XCTAssertEqual(try store.searchRecordings(query: "ПРИВЕТ").count, 1)
        XCTAssertEqual(try store.searchRecordings(query: "HELLO").count, 1)
    }

    func testPercentAndUnderscoreAreMatchedLiterally() async throws {
        let store = try await makeStore(["discount 50% today", "about 50 items", "snake_case", "snakeXcase"])
        let percent = try await store.searchRecordingsAsync(query: "50%")
        XCTAssertEqual(percent.map(\.transcription), ["discount 50% today"])
        let underscore = try await store.searchRecordingsAsync(query: "e_c")
        XCTAssertEqual(underscore.map(\.transcription), ["snake_case"])
    }
}
