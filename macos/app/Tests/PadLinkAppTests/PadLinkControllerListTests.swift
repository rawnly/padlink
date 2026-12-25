import XCTest
@testable import PadLinkApp

final class PadLinkControllerListTests: XCTestCase {
    func testParsesCurrentListOutputForWiredReceiverAndPuck() {
        let output = """
        1-1      28de:1102  wired             Steam Controller
        1-2      28de:1142  wireless receiver Steam Controller Wireless Receiver
        1-3      28de:1304  puck              Steam Controller Wireless Receiver
        """

        let controllers = PadLinkControllerList.parse(output)

        XCTAssertEqual(controllers.map(\.busID), ["1-1", "1-2", "1-3"])
        XCTAssertEqual(controllers.map(\.kind), [.wired, .wirelessReceiver, .puck])
        XCTAssertEqual(controllers.map(\.usbID), ["28de:1102", "28de:1142", "28de:1304"])
        XCTAssertEqual(controllers[2].displayName, "Steam Controller Puck")
    }

    func testIgnoresNoDeviceTextMalformedLinesAndUnexpectedUsbIds() {
        let output = """
        No allowlisted Steam Controller found; run with --help for supported USB IDs.
        1-1      0f0d:00c1  wired             Unsupported vendor
        1-2      28de:1102  puck              Mismatched kind
        1-3      not-a-vid  puck              Broken
        1-4      28de:1304  puck              Steam Controller Wireless Receiver
        1-4      28de:1304  puck              Duplicate
        """

        let controllers = PadLinkControllerList.parse(output)

        XCTAssertEqual(controllers.map(\.busID), ["1-4"])
    }
}
