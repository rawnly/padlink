import XCTest
@testable import PadLinkApp

final class PadLinkLocalAddressTests: XCTestCase {
    func testEligibleAddressesKeepAllowedScopesAndRejectWildcardPublicDownAndMalformed() {
        let candidates = [
            PadLinkLocalAddress.Candidate(interfaceName: "en0", address: "192.168.1.20", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "utun4", address: "100.101.102.103", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en1", address: "169.254.10.2", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "lo0", address: "127.0.0.1", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en0", address: "0.0.0.0", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en0", address: "8.8.8.8", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en0", address: "224.0.0.1", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en0", address: "fe80::1", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en0", address: "not-an-ip", isUp: true),
            PadLinkLocalAddress.Candidate(interfaceName: "en2", address: "10.0.0.5", isUp: false)
        ]

        let addresses = PadLinkLocalAddress.eligible(from: candidates)

        XCTAssertEqual(addresses.map(\.address), [
            "192.168.1.20",
            "100.101.102.103",
            "169.254.10.2",
            "127.0.0.1"
        ])
        XCTAssertEqual(addresses.map(\.scope), [.lan, .tailscale, .linkLocal, .loopback])
        XCTAssertEqual(addresses[1].detail, "utun4 · Tailscale")
        XCTAssertEqual(addresses[3].detail, "lo0 · This Mac only")
    }

    func testScopeRejectsWildcardPublicMulticastAndNonIPv4() {
        XCTAssertNil(PadLinkLocalAddress.scope(forIPv4: "0.0.0.0"))
        XCTAssertNil(PadLinkLocalAddress.scope(forIPv4: "192.0.2.10"))
        XCTAssertNil(PadLinkLocalAddress.scope(forIPv4: "255.255.255.255"))
        XCTAssertNil(PadLinkLocalAddress.scope(forIPv4: "100.63.255.255"))
        XCTAssertNil(PadLinkLocalAddress.scope(forIPv4: "100.128.0.1"))
        XCTAssertEqual(PadLinkLocalAddress.scope(forIPv4: "172.16.0.1"), .lan)
        XCTAssertEqual(PadLinkLocalAddress.scope(forIPv4: "172.31.255.254"), .lan)
        XCTAssertNil(PadLinkLocalAddress.scope(forIPv4: "172.32.0.1"))
    }
}
