import XCTest
import Combine
@testable import OpenSuperWhisper

@MainActor
final class TriggerPermissionTests: XCTestCase {
    func testPermissionSetupWaitsForContinueAndAllowsSkippingInputMonitoring() {
        let permissions = PermissionsManager()
        permissions.isMicrophonePermissionGranted = false
        permissions.isAccessibilityPermissionGranted = false
        permissions.continueFromPermissionSetup()
        XCTAssertTrue(permissions.isPermissionSetupPresented)
        permissions.isMicrophonePermissionGranted = true
        permissions.continueFromPermissionSetup()
        XCTAssertTrue(permissions.isPermissionSetupPresented)
        permissions.isAccessibilityPermissionGranted = true
        XCTAssertTrue(permissions.isPermissionSetupPresented)
        permissions.isInputMonitoringPermissionGranted = true
        XCTAssertTrue(permissions.isPermissionSetupPresented)
        permissions.isInputMonitoringPermissionGranted = false
        permissions.continueFromPermissionSetup()
        XCTAssertFalse(permissions.isPermissionSetupPresented)
        permissions.isMicrophonePermissionGranted = true
        permissions.isAccessibilityPermissionGranted = true
        XCTAssertFalse(permissions.isPermissionSetupPresented)
        permissions.isAccessibilityPermissionGranted = false
        XCTAssertTrue(permissions.isPermissionSetupPresented)
    }

    func testExistingRequiredPermissionsDoNotReopenSetup() {
        let permissions = PermissionsManager()
        permissions.isMicrophonePermissionGranted = true
        permissions.isAccessibilityPermissionGranted = true
        permissions.isInputMonitoringPermissionGranted = false
        XCTAssertFalse(permissions.isPermissionSetupPresented)
    }

    func testInputMonitoringIsOptionalForContinuingPastPermissions() {
        let permissions = PermissionsManager()
        for microphone in [false, true] {
            for accessibility in [false, true] {
                for inputMonitoring in [false, true] {
                    permissions.isMicrophonePermissionGranted = microphone
                    permissions.isAccessibilityPermissionGranted = accessibility
                    permissions.isInputMonitoringPermissionGranted = inputMonitoring
                    XCTAssertEqual(permissions.hasRequiredPermissions, microphone && accessibility)
                }
            }
        }
    }

    func testPermissionGrantAndRevocationReconfigureTriggerOnce() {
        let permissions = CurrentValueSubject<Int, Never>(0)
        let manager = ShortcutManager(registerShortcuts: false)
        var changes = 0
        manager.observeTriggerPermissions(permissions.eraseToAnyPublisher()) { changes += 1 }
        permissions.send(0)
        XCTAssertEqual(changes, 0)
        permissions.send(1)
        permissions.send(1)
        XCTAssertEqual(changes, 1)
        permissions.send(3)
        permissions.send(0)
        permissions.send(3)
        XCTAssertEqual(changes, 4)
    }
}
