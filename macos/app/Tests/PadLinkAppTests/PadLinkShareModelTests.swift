import XCTest
@testable import PadLinkApp

@MainActor
final class PadLinkShareModelTests: XCTestCase {
    private let sampleController = PadLinkController(
        busID: "1-1",
        vendorID: 0x28DE,
        productID: 0x1304,
        kind: .puck
    )
    private let sampleAddress = PadLinkLocalAddress(
        interfaceName: "en0",
        address: "192.168.1.20",
        scope: .lan
    )

    func testRequiresExplicitControllerAndAddressSelectionBeforeStart() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            printf '1-1      28de:1304  puck              Steam Controller Wireless Receiver\\n'
            """
        )
        let model = PadLinkShareModel(
            backend: PadLinkShareProcess(executableURL: helperURL),
            addressProvider: { [self.sampleAddress] }
        )

        await model.refreshDevices()
        model.refreshAddresses()

        XCTAssertEqual(model.controllers.map(\.busID), ["1-1"])
        XCTAssertEqual(model.addresses.map(\.address), ["192.168.1.20"])
        XCTAssertNil(model.selectedControllerID)
        XCTAssertNil(model.selectedAddressID)
        XCTAssertFalse(model.canStart)

        model.selectedControllerID = "1-1"
        XCTAssertFalse(model.canStart)

        model.selectedAddressID = sampleAddress.id
        XCTAssertTrue(model.canStart)
    }

    func testStartStopUsesBundledContractAndReportsListeningThenStopped() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            if [ "$1" = "share" ]; then
              echo "padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend"
              exec /bin/sleep 10
            fi
            printf '1-1      28de:1304  puck              Steam Controller Wireless Receiver\\n'
            """
        )
        let model = PadLinkShareModel(
            backend: PadLinkShareProcess(executableURL: helperURL),
            addressProvider: { [self.sampleAddress] }
        )
        await model.refreshDevices()
        model.refreshAddresses()
        model.selectedControllerID = "1-1"
        model.selectedAddressID = sampleAddress.id

        model.startSharing()
        let started = await waitUntil { model.phase == .listening(endpoint: "192.168.1.20:3240") }
        XCTAssertTrue(started, "phase=\(model.phase) diagnostics=\(model.diagnostics)")
        XCTAssertTrue(model.showsStopButton)
        XCTAssertNil(model.permissionMessage)
        XCTAssertTrue(
            model.diagnostics.contains {
                $0.source == .command
                    && $0.text.hasSuffix("padlink-share share --device 1-1 --listen 192.168.1.20")
            }
        )

        model.stopSharing()
        let stopped = await waitUntil { model.phase == .idle(note: "Stopped. Nothing is being shared.") }
        XCTAssertTrue(stopped)
        XCTAssertFalse(model.isSessionActive)
    }

    func testPermissionFailureShowsActionableHelpWhileListenerStaysUp() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            if [ "$1" = "share" ]; then
              echo "padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend"
              echo "padlink-share: claim failed for 1-1 from 192.168.1.5: libusb_claim_interface 0 on 1-1 failed: Access denied (insufficient permissions) (macOS may need the com.apple.vm.device-access capture entitlement or root for USB capture; this tool does not change system security)" >&2
              exec /bin/sleep 10
            fi
            printf '1-1      28de:1304  puck              Steam Controller Wireless Receiver\\n'
            """
        )
        let model = PadLinkShareModel(
            backend: PadLinkShareProcess(executableURL: helperURL),
            addressProvider: { [self.sampleAddress] }
        )
        await model.refreshDevices()
        model.refreshAddresses()
        model.selectedControllerID = "1-1"
        model.selectedAddressID = sampleAddress.id

        model.startSharing()
        let handled = await waitUntil {
            model.phase == .listening(endpoint: "192.168.1.20:3240")
                && model.permissionMessage == PadLinkShareDiagnostics.permissionHelpText
        }
        XCTAssertTrue(handled)
        XCTAssertTrue(model.isSessionActive)
        XCTAssertTrue(model.diagnostics.contains { $0.source == .standardError })
        XCTAssertTrue(model.canStop)

        model.stopSharing()
        let stopped = await waitUntil { !model.isSessionActive && !model.isStopping }
        XCTAssertTrue(stopped)
    }

    func testListFailureShowsErrorAndClearsSelection() async throws {
        let failingHelperURL = try makeFakeHelper(
            """
            #!/bin/sh
            echo "padlink-share: libusb_get_device_list failed: boom" >&2
            exit 1
            """
        )
        let failingModel = PadLinkShareModel(
            backend: PadLinkShareProcess(executableURL: failingHelperURL),
            addressProvider: { [self.sampleAddress] }
        )
        failingModel.selectedControllerID = "1-1"

        await failingModel.refreshDevices()

        XCTAssertTrue(failingModel.controllers.isEmpty)
        XCTAssertNil(failingModel.selectedControllerID)
        XCTAssertTrue(failingModel.controllerListError?.contains("libusb_get_device_list failed: boom") == true)
    }

    func testUnpluggedStopReasonIsShownAsStoppedNotAttached() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            if [ "$1" = "share" ]; then
              echo "padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend"
              echo "padlink-share: stopped (device unplugged)" >&2
              exit 0
            fi
            printf '1-1      28de:1304  puck              Steam Controller Wireless Receiver\\n'
            """
        )
        let model = PadLinkShareModel(
            backend: PadLinkShareProcess(executableURL: helperURL),
            addressProvider: { [self.sampleAddress] }
        )
        await model.refreshDevices()
        model.refreshAddresses()
        model.selectedControllerID = "1-1"
        model.selectedAddressID = sampleAddress.id

        model.startSharing()
        let stopped = await waitUntil {
            model.phase == .idle(note: "Sharing stopped because the controller was unplugged.")
        }
        XCTAssertTrue(stopped)
        XCTAssertFalse(model.isSessionActive)
        XCTAssertNil(model.selectedControllerID)
        XCTAssertTrue(model.controllers.isEmpty)
        XCTAssertFalse(model.canStart)
    }
}
