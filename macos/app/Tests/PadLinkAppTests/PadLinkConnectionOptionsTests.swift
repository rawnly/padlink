import XCTest
@testable import PadLinkApp

final class PadLinkConnectionOptionsTests: XCTestCase {
    private let lan = PadLinkLocalAddress(interfaceName: "en0", address: "192.168.1.20", scope: .lan)
    private let tailscale = PadLinkLocalAddress(interfaceName: "utun4", address: "100.101.102.103", scope: .tailscale)
    private let bridge = PadLinkLocalAddress(interfaceName: "bridge100", address: "192.168.64.1", scope: .lan)
    private let loopback = PadLinkLocalAddress(interfaceName: "lo0", address: "127.0.0.1", scope: .loopback)
    private let linkLocal = PadLinkLocalAddress(interfaceName: "en1", address: "169.254.10.2", scope: .linkLocal)

    func testGroupsKeepInputOrderAndUseFriendlyTitles() {
        let options = PadLinkConnectionOptions([bridge, tailscale, loopback, lan, linkLocal])

        XCTAssertEqual(options.primary, [tailscale, lan])
        XCTAssertEqual(options.advanced, [bridge, loopback, linkLocal])
        XCTAssertEqual(options.title(for: lan), "Local network")
        XCTAssertEqual(options.title(for: tailscale), "Tailscale")
        XCTAssertEqual(options.title(for: bridge), "Network bridge")
        XCTAssertEqual(options.title(for: loopback), "This Mac only")
        XCTAssertEqual(options.title(for: linkLocal), "Direct connection")
    }

    func testAdvancedOptionsAreNotPromotedWhenThereIsNoPrimaryConnection() {
        let options = PadLinkConnectionOptions([loopback, bridge])

        XCTAssertTrue(options.primary.isEmpty)
        XCTAssertEqual(options.advanced, [loopback, bridge])
    }

    func testOnlyMatchingTitlesNeedAddresses() {
        let other = PadLinkLocalAddress(interfaceName: "en2", address: "10.0.0.5", scope: .lan)
        let options = PadLinkConnectionOptions([lan, other, tailscale])

        XCTAssertEqual(options.title(for: lan), "Local network · 192.168.1.20")
        XCTAssertEqual(options.title(for: other), "Local network · 10.0.0.5")
        XCTAssertEqual(options.title(for: tailscale), "Tailscale")
    }

    func testSameAddressOnDifferentInterfacesIsStillDistinguishable() {
        let other = PadLinkLocalAddress(interfaceName: "en3", address: lan.address, scope: .lan)
        let options = PadLinkConnectionOptions([lan, other])

        XCTAssertEqual(options.primary, [lan, other])
        XCTAssertEqual(options.title(for: lan), "Local network (en0)")
        XCTAssertEqual(options.title(for: other), "Local network (en3)")
    }
}
