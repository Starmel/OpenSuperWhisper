import CoreGraphics
import XCTest
@testable import OpenSuperWhisper

final class EventTapTeardownTests: XCTestCase {

    /// Number of event taps this process has registered with the window server.
    private func ownTapCount() -> Int {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return 0 }
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return 0 }
        let pid = ProcessInfo.processInfo.processIdentifier
        return taps.prefix(Int(count)).filter { $0.tappingProcess == pid }.count
    }

    /// The window server may drop an invalidated tap slightly after the call returns.
    private func waitForTapCount(_ expected: Int) -> Int {
        let deadline = Date().addingTimeInterval(2)
        var count = ownTapCount()
        while count != expected && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            count = ownTapCount()
        }
        return count
    }

    func testStopRemovesTheTapAndRestartDoesNotAccumulate() throws {
        let monitor = ModifierKeyMonitor()
        let baseline = ownTapCount()

        guard monitor.start(modifierKey: .rightOption) else {
            throw XCTSkip("Event tap creation needs Accessibility/Input Monitoring permission")
        }
        XCTAssertEqual(waitForTapCount(baseline + 1), baseline + 1)

        for _ in 0..<3 {
            XCTAssertTrue(monitor.start(modifierKey: .rightOption), "start() after stop() must still work")
        }
        XCTAssertEqual(waitForTapCount(baseline + 1), baseline + 1, "restarts must not leave old taps behind")

        monitor.stop()
        XCTAssertEqual(waitForTapCount(baseline), baseline, "stop() must unregister the tap")
    }
}
