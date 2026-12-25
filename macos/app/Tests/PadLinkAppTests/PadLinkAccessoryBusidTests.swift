import XCTest
import PadLinkShareCore

final class PadLinkAccessoryBusidTests: XCTestCase {
    private let allowedBusidBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-".utf8)

    private func busid(for vendorID: UInt16, _ productID: UInt16, serial: String?) -> String? {
        var out = [CChar](repeating: 0, count: Int(USBIP_BUSID_SIZE))
        let status: Int32
        if let serial {
            status = serial.withCString { serialPointer in
                padlink_accessory_busid_from_serial(vendorID, productID, serialPointer, &out)
            }
        } else {
            status = padlink_accessory_busid_from_serial(vendorID, productID, nil, &out)
        }
        return status == 0 ? String(cString: out) : nil
    }

    private func parseSnapshot(
        registryID: UInt64,
        serial: String?
    ) -> padlink_accessory_snapshot {
        var device = [UInt8](repeating: 0, count: 18)
        device[0] = 18
        device[1] = 0x01
        device[2] = 0x00
        device[3] = 0x02
        device[7] = 64
        device[8] = 0xDE
        device[9] = 0x28
        device[10] = 0x04
        device[11] = 0x13
        device[12] = 0x10
        device[13] = 0x01
        device[14] = 1
        device[17] = 1
        var snapshot = padlink_accessory_snapshot()
        var error = [CChar](repeating: 0, count: 256)
        let status: Int32
        if let serial {
            status = serial.withCString { serialPointer in
                padlink_accessory_snapshot_parse_with_serial(
                    device, device.count, nil, 0, registryID, serialPointer,
                    &snapshot, &error, error.count
                )
            }
        } else {
            status = padlink_accessory_snapshot_parse_with_serial(
                device, device.count, nil, 0, registryID, nil,
                &snapshot, &error, error.count
            )
        }
        XCTAssertEqual(status, 0, "parse failed: \(String(cString: error))")
        return snapshot
    }

    private func fieldString<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    func testStableBusidFormatsVidPidAndSerialTail() {
        let value = busid(for: 0x28DE, 0x1304, serial: "FXB9962103800")
        XCTAssertEqual(value, "0-28de1304-FXB9962103800")
        XCTAssertLessThan(value?.utf8.count ?? 0, Int(USBIP_BUSID_SIZE))
    }

    func testStableBusidSanitizesDisallowedSerialBytes() {
        let value = busid(for: 0x28DE, 0x1304, serial: "  FXB 996/210:38\t\n")
        XCTAssertEqual(value, "0-28de1304-FXB-996-210-38")
        XCTAssertTrue(value?.utf8.allSatisfy(allowedBusidBytes.contains) == true)

        // Multi-byte and control bytes each map to '-', so the result stays ASCII-safe.
        let noisy = busid(for: 0x28DE, 0x1304, serial: "PUCK-\u{00E9}\u{0001}")
        XCTAssertEqual(noisy, "0-28de1304-PUCK----")
        XCTAssertTrue(noisy?.utf8.allSatisfy(allowedBusidBytes.contains) == true)
    }

    func testStableBusidBoundsLongSerialToTailAndFitsBusidSize() {
        let value = busid(for: 0x28DE, 0x1304, serial: "0123456789abcdefghijklmnopqrst")
        XCTAssertEqual(value, "0-28de1304-abcdefghijklmnopqrst")
        XCTAssertEqual(value?.utf8.count, 31)
        XCTAssertLessThan(value?.utf8.count ?? 0, Int(USBIP_BUSID_SIZE))
    }

    func testStableBusidIsDeterministicForSameSerial() {
        let first = busid(for: 0x28DE, 0x1304, serial: "FXB9962103800")
        let second = busid(for: 0x28DE, 0x1304, serial: "FXB9962103800")
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, busid(for: 0x28DE, 0x1304, serial: "FXB9962103801"))
        XCTAssertNotEqual(first, busid(for: 0x28DE, 0x1304, serial: "fXb9962103800"))
        XCTAssertNotEqual(first, busid(for: 0x28DE, 0x1102, serial: "FXB9962103800"))
    }

    func testStableBusidRejectsMissingOrBlankSerial() {
        XCTAssertNil(busid(for: 0x28DE, 0x1304, serial: nil))
        XCTAssertNil(busid(for: 0x28DE, 0x1304, serial: ""))
        XCTAssertNil(busid(for: 0x28DE, 0x1304, serial: " \t\r\n"))

        var out = [CChar](repeating: 0x7F, count: Int(USBIP_BUSID_SIZE))
        XCTAssertEqual(padlink_accessory_busid_from_serial(0x28DE, 0x1304, nil, &out), -1)
        XCTAssertEqual(out[0], 0)
    }

    func testSnapshotParseYieldsSameBusidForSameSerialAcrossReenumerations() {
        let first = parseSnapshot(registryID: 4309724182, serial: "FXB9962103800")
        let second = parseSnapshot(registryID: 4309725292, serial: "FXB9962103800")
        XCTAssertEqual(fieldString(first.info.busid), "0-28de1304-FXB9962103800")
        XCTAssertEqual(fieldString(first.info.busid), fieldString(second.info.busid))
        XCTAssertEqual(
            fieldString(first.info.path),
            "/sys/devices/padlink/0-28de1304-FXB9962103800"
        )
        XCTAssertEqual(fieldString(first.info.path), fieldString(second.info.path))
    }

    func testSnapshotParseFallsBackToRegistryBusidWithoutSerial() {
        let first = parseSnapshot(registryID: 4309724182, serial: nil)
        let second = parseSnapshot(registryID: 4309725292, serial: nil)
        XCTAssertEqual(fieldString(first.info.busid), "0-4309724182")
        XCTAssertEqual(fieldString(second.info.busid), "0-4309725292")
        XCTAssertEqual(fieldString(first.info.path), "/sys/devices/padlink/0-4309724182")

        // The legacy NULL-serial entry point keeps the registryID fallback contract.
        var device = [UInt8](repeating: 0, count: 18)
        device[0] = 18
        device[1] = 0x01
        device[8] = 0xDE
        device[9] = 0x28
        device[10] = 0x04
        device[11] = 0x13
        var snapshot = padlink_accessory_snapshot()
        var error = [CChar](repeating: 0, count: 256)
        XCTAssertEqual(
            padlink_accessory_snapshot_parse(
                device, device.count, nil, 0, 77, &snapshot, &error, error.count
            ),
            0
        )
        XCTAssertEqual(fieldString(snapshot.info.busid), "0-77")
    }
}
