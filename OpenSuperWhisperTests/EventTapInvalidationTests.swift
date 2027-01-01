import CoreGraphics
import Foundation
import XCTest
@testable import OpenSuperWhisper

final class EventTapInvalidationTests: XCTestCase {
    private func makeTestMachPort() throws -> CFMachPort {
        var context = CFMachPortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        var shouldFree = DarwinBoolean(false)
        return try XCTUnwrap(
            CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, &context, &shouldFree)
        )
    }

    private func ownEventTapIDs() -> Set<UInt32> {
        let pid = getpid()
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        let capacity = count + 16
        var list = Array(repeating: CGEventTapInformation(), count: Int(capacity))
        guard CGGetEventTapList(capacity, &list, &count) == .success else {
            return []
        }
        return Set(list.prefix(Int(count)).filter { $0.tappingProcess == pid }.map(\.eventTapID))
    }

    // Case A: ModifierKeyMonitor.stop() invalidates the CFMachPort and removes its run loop source.
    @MainActor
    func testModifierKeyMonitorStopInvalidatesMachPortAndRemovesRunLoopSource() throws {
        var createdPorts: [CFMachPort] = []
        let monitor = ModifierKeyMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            createdPorts.append(port)
            return port
        }

        monitor.start(modifierKey: .rightOption)
        let port = try XCTUnwrap(createdPorts.first)
        let source = try XCTUnwrap(monitor.runLoopSource)
        XCTAssertTrue(CFMachPortIsValid(port))
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes))

        monitor.stop()

        XCTAssertFalse(CFMachPortIsValid(port), "stop() must invalidate the CFMachPort")
        XCTAssertFalse(
            CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes),
            "stop() must remove the CFRunLoopSource from the main run loop"
        )
        XCTAssertNil(monitor.runLoopSource)
    }

    // Case B: MouseButtonMonitor.stop() invalidates the CFMachPort and removes its run loop source.
    @MainActor
    func testMouseButtonMonitorStopInvalidatesMachPortAndRemovesRunLoopSource() throws {
        var createdPorts: [CFMachPort] = []
        let monitor = MouseButtonMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            createdPorts.append(port)
            return port
        }

        monitor.start(mouseButton: .middle)
        let port = try XCTUnwrap(createdPorts.first)
        let source = try XCTUnwrap(monitor.runLoopSource)
        XCTAssertTrue(CFMachPortIsValid(port))
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes))

        monitor.stop()

        XCTAssertFalse(CFMachPortIsValid(port), "stop() must invalidate the CFMachPort")
        XCTAssertFalse(
            CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes),
            "stop() must remove the CFRunLoopSource from the main run loop"
        )
        XCTAssertNil(monitor.runLoopSource)
    }

    // Case C: Repeated start() calls invalidate each previous CFMachPort so taps do not accumulate.
    @MainActor
    func testRepeatedStartInvalidatesPreviousMachPorts() throws {
        var modifierPorts: [CFMachPort] = []
        let modifierMonitor = ModifierKeyMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            modifierPorts.append(port)
            return port
        }
        defer { modifierMonitor.stop() }

        modifierMonitor.start(modifierKey: .rightOption)
        modifierMonitor.start(modifierKey: .leftOption)
        modifierMonitor.start(modifierKey: .rightCommand)

        XCTAssertEqual(modifierPorts.count, 3)
        XCTAssertFalse(CFMachPortIsValid(modifierPorts[0]))
        XCTAssertFalse(CFMachPortIsValid(modifierPorts[1]))
        XCTAssertTrue(CFMachPortIsValid(modifierPorts[2]))

        var mousePorts: [CFMachPort] = []
        let mouseMonitor = MouseButtonMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            mousePorts.append(port)
            return port
        }
        defer { mouseMonitor.stop() }

        mouseMonitor.start(mouseButton: .middle)
        mouseMonitor.start(mouseButton: .button4)
        mouseMonitor.start(mouseButton: .button5)

        XCTAssertEqual(mousePorts.count, 3)
        XCTAssertFalse(CFMachPortIsValid(mousePorts[0]))
        XCTAssertFalse(CFMachPortIsValid(mousePorts[1]))
        XCTAssertTrue(CFMachPortIsValid(mousePorts[2]))
    }

    // Case D: start(.none) invalidates the active CFMachPort and leaves no active source.
    @MainActor
    func testStartNoneInvalidatesActiveMachPort() throws {
        var modifierPorts: [CFMachPort] = []
        let modifierMonitor = ModifierKeyMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            modifierPorts.append(port)
            return port
        }

        modifierMonitor.start(modifierKey: .rightOption)
        let modifierPort = try XCTUnwrap(modifierPorts.first)
        modifierMonitor.start(modifierKey: .none)
        XCTAssertFalse(CFMachPortIsValid(modifierPort))
        XCTAssertNil(modifierMonitor.runLoopSource)

        var mousePorts: [CFMachPort] = []
        let mouseMonitor = MouseButtonMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            mousePorts.append(port)
            return port
        }

        mouseMonitor.start(mouseButton: .middle)
        let mousePort = try XCTUnwrap(mousePorts.first)
        mouseMonitor.start(mouseButton: .none)
        XCTAssertFalse(CFMachPortIsValid(mousePort))
        XCTAssertNil(mouseMonitor.runLoopSource)
    }

    // Case E: Calling stop() from a background thread still removes the source from CFRunLoopGetMain() and invalidates the port.
    @MainActor
    func testCrossThreadStopRemovesSourceFromMainRunLoopAndInvalidatesPort() async throws {
        var modifierPorts: [CFMachPort] = []
        let modifierMonitor = ModifierKeyMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            modifierPorts.append(port)
            return port
        }
        modifierMonitor.start(modifierKey: .rightOption)
        let modifierPort = try XCTUnwrap(modifierPorts.first)
        let modifierSource = try XCTUnwrap(modifierMonitor.runLoopSource)

        var mousePorts: [CFMachPort] = []
        let mouseMonitor = MouseButtonMonitor { _, _, _ in
            guard let port = try? self.makeTestMachPort() else { return nil }
            mousePorts.append(port)
            return port
        }
        mouseMonitor.start(mouseButton: .middle)
        let mousePort = try XCTUnwrap(mousePorts.first)
        let mouseSource = try XCTUnwrap(mouseMonitor.runLoopSource)

        nonisolated(unsafe) let modifier = modifierMonitor
        nonisolated(unsafe) let mouse = mouseMonitor
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                modifier.stop()
                mouse.stop()
                continuation.resume()
            }
        }

        XCTAssertFalse(CFMachPortIsValid(modifierPort))
        XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), modifierSource, .commonModes))
        XCTAssertFalse(CFMachPortIsValid(mousePort))
        XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), mouseSource, .commonModes))
    }

    // Case F: deinit invalidates the active CFMachPort when a monitor instance is deallocated.
    @MainActor
    func testDeinitInvalidatesActiveMachPorts() throws {
        var modifierPort: CFMachPort?
        do {
            let monitor = ModifierKeyMonitor { _, _, _ in
                let port = try? self.makeTestMachPort()
                modifierPort = port
                return port
            }
            monitor.start(modifierKey: .rightOption)
            XCTAssertTrue(CFMachPortIsValid(try XCTUnwrap(modifierPort)))
        }
        XCTAssertFalse(CFMachPortIsValid(try XCTUnwrap(modifierPort)))

        var mousePort: CFMachPort?
        do {
            let monitor = MouseButtonMonitor { _, _, _ in
                let port = try? self.makeTestMachPort()
                mousePort = port
                return port
            }
            monitor.start(mouseButton: .middle)
            XCTAssertTrue(CFMachPortIsValid(try XCTUnwrap(mousePort)))
        }
        XCTAssertFalse(CFMachPortIsValid(try XCTUnwrap(mousePort)))
    }

    // Case G1: Real CGEvent.tapCreate + CGGetEventTapList verification for ModifierKeyMonitor.
    @MainActor
    func testRealModifierKeyCGEventTapDoesNotAccumulateInWindowServer() throws {
        let baseline = ownEventTapIDs()

        let modifierMonitor = ModifierKeyMonitor()
        defer { modifierMonitor.stop() }
        modifierMonitor.start(modifierKey: .rightOption)
        guard modifierMonitor.runLoopSource != nil else {
            throw XCTSkip("Accessibility/Input Monitoring permission unavailable for real ModifierKeyMonitor CGEvent.tapCreate")
        }

        let afterModifierStart = ownEventTapIDs().subtracting(baseline)
        XCTAssertEqual(afterModifierStart.count, 1, "Expected 1 active modifier tap in WindowServer")

        modifierMonitor.start(modifierKey: .leftOption)
        let afterModifierRestart = ownEventTapIDs().subtracting(baseline)
        XCTAssertEqual(afterModifierRestart.count, 1, "Restarting ModifierKeyMonitor must not accumulate taps")

        modifierMonitor.stop()
        XCTAssertTrue(
            ownEventTapIDs().subtracting(baseline).isEmpty,
            "Stopping ModifierKeyMonitor must remove the tap from WindowServer"
        )
    }

    // Case G2: Real CGEvent.tapCreate + CGGetEventTapList verification for MouseButtonMonitor.
    @MainActor
    func testRealMouseButtonCGEventTapDoesNotAccumulateInWindowServer() throws {
        let baseline = ownEventTapIDs()

        let mouseMonitor = MouseButtonMonitor()
        defer { mouseMonitor.stop() }
        mouseMonitor.start(mouseButton: .middle)
        guard mouseMonitor.runLoopSource != nil else {
            throw XCTSkip("Accessibility permission unavailable for real MouseButtonMonitor defaultTap CGEvent.tapCreate")
        }

        let afterMouseStart = ownEventTapIDs().subtracting(baseline)
        XCTAssertEqual(afterMouseStart.count, 1, "Expected 1 active mouse tap in WindowServer")

        mouseMonitor.start(mouseButton: .button4)
        let afterMouseRestart = ownEventTapIDs().subtracting(baseline)
        XCTAssertEqual(afterMouseRestart.count, 1, "Restarting MouseButtonMonitor must not accumulate taps")

        mouseMonitor.stop()
        XCTAssertTrue(
            ownEventTapIDs().subtracting(baseline).isEmpty,
            "Stopping MouseButtonMonitor must remove the tap from WindowServer"
        )
    }
}
