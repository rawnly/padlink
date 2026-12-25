import XCTest
@testable import PadLinkApp

@MainActor
final class PadLinkShareProcessTests: XCTestCase {
    func testBundledHelperURLIsSiblingInContentsMacOS() {
        let appExecutable = URL(fileURLWithPath: "/Applications/PadLink.app/Contents/MacOS/PadLinkApp")
        let helper = PadLinkShareProcess.bundledHelperURL(forExecutable: appExecutable)
        XCTAssertEqual(helper.path, "/Applications/PadLink.app/Contents/MacOS/padlink-share")
    }

    func testMissingBundledHelperDoesNotFallBackAndReportsExpectedPath() throws {
        let directory = try makeTemporaryDirectory()
        let missingURL = directory.appendingPathComponent("padlink-share")
        let backend = PadLinkShareProcess(executableURL: missingURL)
        let controller = PadLinkController(busID: "1-1", vendorID: 0x28DE, productID: 0x1304, kind: .puck)
        let address = PadLinkLocalAddress(interfaceName: "en0", address: "192.168.1.20", scope: .lan)

        do {
            _ = try backend.startShare(controller: controller, listenAddress: address)
            XCTFail("Expected missing bundled helper to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(missingURL.path))
            XCTAssertTrue(error.localizedDescription.contains("does not fall back"))
        }
    }

    func testListParsesFakeHelperOutput() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            printf '1-1      28de:1304  puck              Steam Controller Wireless Receiver\\n'
            """
        )
        let backend = PadLinkShareProcess(executableURL: helperURL)

        let controllers = try await backend.listControllers()

        XCTAssertEqual(controllers.count, 1)
        XCTAssertEqual(controllers.first?.busID, "1-1")
        XCTAssertEqual(controllers.first?.kind, PadLinkController.Kind.puck)
    }

    func testListSurfacesHelperFailure() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            echo "padlink-share: libusb_get_device_list failed: boom" >&2
            exit 1
            """
        )
        let backend = PadLinkShareProcess(executableURL: helperURL)

        do {
            _ = try await backend.listControllers()
            XCTFail("Expected list failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("libusb_get_device_list failed: boom"))
        }
    }

    func testShareStreamsLaunchArgumentsAndStandardOutput() async throws {
        let helperURL = try makeFakeHelper(
            """
            #!/bin/sh
            if [ "$1" = "share" ]; then
              echo "padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend"
              exec /bin/sleep 10
            fi
            exit 2
            """
        )
        let backend = PadLinkShareProcess(executableURL: helperURL)
        let controller = PadLinkController(busID: "1-1", vendorID: 0x28DE, productID: 0x1304, kind: .puck)
        let address = PadLinkLocalAddress(interfaceName: "en0", address: "192.168.1.20", scope: .lan)

        let stream = try backend.startShare(controller: controller, listenAddress: address)
        var iterator = stream.makeAsyncIterator()
        let launching = await iterator.next()
        let output = await iterator.next()

        XCTAssertEqual(
            launching,
            PadLinkShareEvent.launching(arguments: ["share", "--device", "1-1", "--listen", "192.168.1.20"])
        )
        XCTAssertEqual(
            output,
            PadLinkShareEvent.standardOutput("padlink-share: listening on 192.168.1.20:3240; sharing 1-1 (28de:1304, puck) via libusb backend")
        )

        backend.stopShare()
        let exit = await iterator.next()
        if case .exited = exit {
            // Expected after signalling the fake helper.
        } else {
            XCTFail("Expected helper exit event, got \(String(describing: exit))")
        }
    }
}
