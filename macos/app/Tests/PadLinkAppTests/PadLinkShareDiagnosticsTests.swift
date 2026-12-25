import XCTest
@testable import PadLinkApp

final class PadLinkShareDiagnosticsTests: XCTestCase {
    func testListeningEndpointComesFromCurrentHelperLine() {
        let line = "padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend"
        XCTAssertEqual(PadLinkShareDiagnostics.listeningEndpoint(in: line), "192.168.1.20:3240")
        XCTAssertNil(PadLinkShareDiagnostics.listeningEndpoint(in: "some other output"))
        XCTAssertNil(PadLinkShareDiagnostics.listeningEndpoint(in: "padlink-share: listening on "))
    }

    func testPermissionHelpMatchesLibusbAccessAndClaimErrors() {
        let openLine = "padlink-share: claim failed for 1-1 from 192.168.1.5: libusb_open 1-1 failed: Access denied (insufficient permissions) (macOS may need the com.apple.vm.device-access capture entitlement or root, or another driver holds the device; this tool does not change system security)"
        let claimLine = "padlink-share: claim failed for 1-1 from 192.168.1.5: libusb_claim_interface 0 on 1-1 failed: Access denied (insufficient permissions) (macOS may need the com.apple.vm.device-access capture entitlement or root for USB capture; this tool does not change system security)"

        XCTAssertEqual(PadLinkShareDiagnostics.permissionHelp(in: openLine), PadLinkShareDiagnostics.permissionHelpText)
        XCTAssertEqual(PadLinkShareDiagnostics.permissionHelp(in: claimLine), PadLinkShareDiagnostics.permissionHelpText)
        XCTAssertTrue(PadLinkShareDiagnostics.permissionHelpText.contains("Stop sharing"))
        XCTAssertTrue(PadLinkShareDiagnostics.permissionHelpText.contains("Diagnostics"))
        XCTAssertNil(PadLinkShareDiagnostics.permissionHelp(in: "padlink-share: released device 1-1"))
    }

    func testStopReasonAndFirstErrorDoNotTreatPermissionAsGenericFailure() {
        let listening = "padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend"
        let permission = "padlink-share: claim failed for 1-1: libusb_claim_interface 0 failed: Access denied (com.apple.vm.device-access)"
        let bindError = "padlink-share: cannot bind 192.168.1.20:3240: Address already in use"
        let stopped = "padlink-share: stopped (device unplugged)"
        let released = "padlink-share: released device 1-1"

        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: listening))
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: permission))
        XCTAssertEqual(PadLinkShareDiagnostics.firstError(in: bindError), "cannot bind 192.168.1.20:3240: Address already in use")
        XCTAssertEqual(PadLinkShareDiagnostics.stopReason(in: stopped), "device unplugged")
        XCTAssertNil(PadLinkShareDiagnostics.stopReason(in: released))
    }

    func testAccessoryPermissionHelpMatchesAccessoryErrors() {
        let openLine = "padlink-share: claim failed for 0-4294967295 from 192.168.1.5: AccessoryAccess open failed for 0-4294967295: The controller is already in use (domain=AAErrorDomain code=3)"
        let interfaceLine = "padlink-share: claim failed for 0-4294967295 from 192.168.1.5: IOUSBHostInterface init failed (domain=IOUSBHostErrorDomain code=-536870199) AppleUSBHostFrameworkInterfaceClient"
        let unassignedLine = "padlink-share: claim failed for 0-4294967295 from 192.168.1.5: controller 0-4294967295 is no longer assigned or attached; assign it from the menu bar Virtual Machine Accessories menu"

        XCTAssertEqual(PadLinkShareDiagnostics.permissionHelp(in: openLine), PadLinkShareDiagnostics.accessoryPermissionHelpText)
        XCTAssertEqual(PadLinkShareDiagnostics.permissionHelp(in: interfaceLine), PadLinkShareDiagnostics.accessoryPermissionHelpText)
        XCTAssertEqual(PadLinkShareDiagnostics.permissionHelp(in: unassignedLine), PadLinkShareDiagnostics.accessoryPermissionHelpText)
        XCTAssertTrue(PadLinkShareDiagnostics.accessoryPermissionHelpText.contains("Virtual Machine Accessories"))
        XCTAssertTrue(PadLinkShareDiagnostics.accessoryPermissionHelpText.contains("Claim USB Accessory"))
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: openLine))
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: interfaceLine))
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: unassignedLine))
    }

    func testAccessorySuccessLinesDoNotShowPermissionWarning() {
        let opened = "padlink-share: opened accessory 4309724182 via AccessoryAccess (config=1 interfaces=7 pipes=13)"
        let claimed = "padlink-share: claimed device 0-4309724182 (28de:1304 puck) for 100.92.213.69 via accessory backend"
        XCTAssertNil(PadLinkShareDiagnostics.permissionHelp(in: opened))
        XCTAssertNil(PadLinkShareDiagnostics.permissionHelp(in: claimed))
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: opened))
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: claimed))
    }

    func testAccessoryBackendListeningLineAndStopReasonParse() {
        let listening = "padlink-share: listening on 192.168.1.20:3240; sharing 0-4294967295 (28de:1304, puck) via accessory backend"
        XCTAssertEqual(PadLinkShareDiagnostics.listeningEndpoint(in: listening), "192.168.1.20:3240")
        XCTAssertEqual(PadLinkShareDiagnostics.stopReason(in: "padlink-share: stopped (device unplugged)"), "device unplugged")
        XCTAssertEqual(PadLinkShareDiagnostics.stopReason(in: "padlink-share: stopped (stop requested)"), "stop requested")
        XCTAssertNil(PadLinkShareDiagnostics.firstError(in: "padlink-share: released device 0-4294967295"))
    }
}
