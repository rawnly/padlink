import XCTest
@testable import PadLinkApp

final class FakeAccessorySessionHandle: PadLinkAccessorySessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var stops = 0
    private var destroys = 0

    func requestStop() {
        lock.lock()
        stops += 1
        lock.unlock()
    }

    func destroy() {
        lock.lock()
        destroys += 1
        lock.unlock()
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    var destroyCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return destroys
    }
}

@MainActor
final class FakeAccessoryEngine: PadLinkAccessoryEngine {
    var backendDescription = "Fake AccessoryAccess engine"
    var controllerGuidance: String? =
        "Assign the controller from the menu bar Virtual Machine Accessories menu; sign with Claim USB Accessory."
    var devices: [PadLinkAccessoryDevice] = []
    var listError: Error?
    var startError: Error?
    private(set) var listCallCount = 0
    private(set) var startedDevices: [PadLinkAccessoryDevice] = []
    private(set) var startedAddresses: [PadLinkLocalAddress] = []
    private(set) var startedShareNames: [String] = []
    private(set) var handle: FakeAccessorySessionHandle?
    private var logHandler: (@Sendable (Bool, String) -> Void)?
    private var exitHandler: (@Sendable (Int32) -> Void)?

    func listAccessories() async throws -> [PadLinkAccessoryDevice] {
        listCallCount += 1
        if let listError {
            throw listError
        }
        return devices
    }

    func startSession(
        device: PadLinkAccessoryDevice,
        listenAddress: PadLinkLocalAddress,
        shareName: String,
        log: @escaping @Sendable (Bool, String) -> Void,
        exit: @escaping @Sendable (Int32) -> Void
    ) throws -> PadLinkAccessorySessionHandle {
        if let startError {
            throw startError
        }
        let session = FakeAccessorySessionHandle()
        handle = session
        logHandler = log
        exitHandler = exit
        startedDevices.append(device)
        startedAddresses.append(listenAddress)
        startedShareNames.append(shareName)
        return session
    }

    func emitLog(isStdout: Bool, line: String) {
        logHandler?(isStdout, line)
    }

    func emitExit(_ status: Int32) {
        exitHandler?(status)
    }
}

@MainActor
final class PadLinkAccessoryBackendTests: XCTestCase {
    private let sampleDevice = PadLinkAccessoryDevice(
        registryID: 4294967295,
        busID: "0-4294967295",
        vendorID: 0x28DE,
        productID: 0x1304,
        kind: .puck,
        interfaceCount: 7,
        configured: true
    )
    private let sampleAddress = PadLinkLocalAddress(
        interfaceName: "en0",
        address: "192.168.1.20",
        scope: .lan
    )

    func testListMapsAccessoryDevicesToExplicitControllers() async throws {
        let engine = FakeAccessoryEngine()
        engine.devices = [sampleDevice]
        let backend = PadLinkAccessoryBackend(engine: engine, shareName: "PadLink Test Mac")

        let controllers = try await backend.listControllers()

        XCTAssertEqual(engine.listCallCount, 1)
        XCTAssertEqual(controllers.count, 1)
        XCTAssertEqual(controllers.first?.busID, "0-4294967295")
        XCTAssertEqual(controllers.first?.registryID, 4294967295)
        XCTAssertEqual(controllers.first?.vendorID, 0x28DE)
        XCTAssertEqual(controllers.first?.productID, 0x1304)
        XCTAssertEqual(controllers.first?.kind, .puck)
        XCTAssertEqual(controllers.first?.interfaceCount, 7)
        XCTAssertEqual(controllers.first?.configured, true)
        XCTAssertEqual(backend.controllerGuidance, engine.controllerGuidance)
        XCTAssertEqual(backend.backendDescription, "Fake AccessoryAccess engine")
    }

    func testStartRequiresRegistryIDAndStreamsLogsAndExit() async throws {
        let engine = FakeAccessoryEngine()
        let backend = PadLinkAccessoryBackend(engine: engine, shareName: "PadLink Test Mac")
        let unbound = PadLinkController(
            busID: "0-1",
            vendorID: 0x28DE,
            productID: 0x1304,
            kind: .puck
        )
        XCTAssertThrowsError(try backend.startShare(controller: unbound, listenAddress: sampleAddress)) { error in
            XCTAssertEqual(error as? PadLinkShareLaunchError, .missingRegistryID)
        }

        let stream = try backend.startShare(controller: sampleDevice.controller, listenAddress: sampleAddress)
        var iterator = stream.makeAsyncIterator()
        let launched = await iterator.next()
        XCTAssertEqual(
            launched,
            .launching(arguments: [
                "start",
                "--device", "0-4294967295",
                "--listen", "192.168.1.20",
                "--port", "3240",
            ])
        )
        XCTAssertEqual(engine.startedDevices, [sampleDevice])
        XCTAssertEqual(engine.startedAddresses, [sampleAddress])
        XCTAssertEqual(engine.startedShareNames, ["PadLink Test Mac"])

        XCTAssertThrowsError(
            try backend.startShare(controller: sampleDevice.controller, listenAddress: sampleAddress)
        ) { error in
            XCTAssertEqual(error as? PadLinkShareLaunchError, .alreadySharing)
        }

        engine.emitLog(
            isStdout: true,
            line: "padlink-share: listening on 192.168.1.20:3240; sharing 0-4294967295 (28de:1304, puck) via accessory backend"
        )
        engine.emitLog(isStdout: false, line: "padlink-share: released device 0-4294967295")
        let firstLog = await iterator.next()
        let secondLog = await iterator.next()
        XCTAssertEqual(
            firstLog,
            .standardOutput(
                "padlink-share: listening on 192.168.1.20:3240; sharing 0-4294967295 (28de:1304, puck) via accessory backend"
            )
        )
        XCTAssertEqual(secondLog, .standardError("padlink-share: released device 0-4294967295"))

        backend.stopShare()
        XCTAssertEqual(engine.handle?.stopCount, 1)

        engine.emitExit(0)
        let exited = await iterator.next()
        XCTAssertEqual(exited, .exited(.exited(code: 0)))
        let destroyed = await waitUntil { engine.handle?.destroyCount == 1 }
        XCTAssertTrue(destroyed)
    }

    func testRegistrationFailureIsActionable() async throws {
        let engine = FakeAccessoryEngine()
        engine.listError = PadLinkShareLaunchError.accessoryRegistrationFailed(
            message: "AccessoryAccess unavailable: enable Claim USB Accessory and assign from the Virtual Machine Accessories menu."
        )
        let backend = PadLinkAccessoryBackend(engine: engine)

        do {
            _ = try await backend.listControllers()
            XCTFail("Expected registration failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Claim USB Accessory"))
            XCTAssertTrue(error.localizedDescription.contains("Virtual Machine Accessories"))
        }
    }

    func testModelShowsAccessoryGuidanceWhenNoControllerIsAssigned() async throws {
        let engine = FakeAccessoryEngine()
        engine.devices = []
        let model = PadLinkShareModel(
            backend: PadLinkAccessoryBackend(engine: engine),
            addressProvider: { [self.sampleAddress] }
        )

        await model.refreshDevices()

        XCTAssertTrue(model.controllers.isEmpty)
        XCTAssertNil(model.controllerListError)
        XCTAssertEqual(model.controllerGuidance, engine.controllerGuidance)
        XCTAssertTrue(model.controllerGuidance?.contains("Virtual Machine Accessories") == true)
        XCTAssertTrue(model.controllerGuidance?.contains("Claim USB Accessory") == true)
    }

    func testModelShowsRegistrationErrorFromAccessoryBackend() async throws {
        let engine = FakeAccessoryEngine()
        engine.listError = PadLinkShareLaunchError.accessoryRegistrationFailed(
            message: "AccessoryAccess listener registration failed: enable Claim USB Accessory and assign from the Virtual Machine Accessories menu."
        )
        let model = PadLinkShareModel(
            backend: PadLinkAccessoryBackend(engine: engine),
            addressProvider: { [self.sampleAddress] }
        )

        await model.refreshDevices()

        XCTAssertTrue(model.controllers.isEmpty)
        XCTAssertNil(model.controllerGuidance)
        XCTAssertTrue(model.controllerListError?.contains("Claim USB Accessory") == true)
        XCTAssertTrue(model.controllerListError?.contains("Virtual Machine Accessories") == true)
    }

    func testAccessoryClaimFailureShowsActionableHelpWhileListenerStaysUp() async throws {
        let engine = FakeAccessoryEngine()
        engine.devices = [sampleDevice]
        let model = PadLinkShareModel(
            backend: PadLinkAccessoryBackend(engine: engine, shareName: "PadLink Test Mac"),
            addressProvider: { [self.sampleAddress] }
        )
        await model.refreshDevices()
        model.refreshAddresses()
        model.selectedControllerID = sampleDevice.busID
        model.selectedAddressID = sampleAddress.id

        model.startSharing()
        engine.emitLog(
            isStdout: true,
            line: "padlink-share: listening on 192.168.1.20:3240; sharing 0-4294967295 (28de:1304, puck) via accessory backend"
        )
        let listening = await waitUntil {
            model.phase == .listening(endpoint: "192.168.1.20:3240")
        }
        XCTAssertTrue(listening)

        engine.emitLog(
            isStdout: false,
            line: "padlink-share: claim failed for 0-4294967295 from 192.168.1.5: AccessoryAccess open failed for 0-4294967295: The controller is already in use (domain=AAErrorDomain code=3)"
        )
        let helped = await waitUntil {
            model.permissionMessage == PadLinkShareDiagnostics.accessoryPermissionHelpText
        }
        XCTAssertTrue(helped)
        XCTAssertTrue(model.isSessionActive)
        XCTAssertTrue(model.canStop)

        model.stopSharing()
        XCTAssertEqual(engine.handle?.stopCount, 1)
        engine.emitExit(0)
        let stopped = await waitUntil {
            model.phase == .idle(note: "Stopped. Nothing is being shared.")
        }
        XCTAssertTrue(stopped)
        let destroyed = await waitUntil { engine.handle?.destroyCount == 1 }
        XCTAssertTrue(destroyed)
    }

    func testClaimedDeviceShowsAttachedPeerAndReleaseClearsIt() async throws {
        let engine = FakeAccessoryEngine()
        engine.devices = [sampleDevice]
        let model = PadLinkShareModel(
            backend: PadLinkAccessoryBackend(engine: engine),
            addressProvider: { [self.sampleAddress] }
        )
        await model.refreshDevices()
        model.refreshAddresses()
        model.selectedControllerID = sampleDevice.busID
        model.selectedAddressID = sampleAddress.id
        model.startSharing()
        engine.emitLog(
            isStdout: true,
            line: "padlink-share: listening on 192.168.1.20:3240; sharing 0-4294967295 (28de:1304, puck) via accessory backend"
        )
        _ = await waitUntil { model.phase == .listening(endpoint: "192.168.1.20:3240") }

        engine.emitLog(isStdout: false, line: "padlink-share: opened accessory 4309725292 via AccessoryAccess (config=1 interfaces=7 pipes=13)")
        engine.emitLog(isStdout: false, line: "padlink-share: claimed device 0-4294967295 (28de:1304 puck) for 100.92.213.69 via accessory backend")
        let attached = await waitUntil { model.attachedPeer == "100.92.213.69" }
        XCTAssertTrue(attached)
        XCTAssertTrue(model.diagnostics.allSatisfy { $0.source != .standardError })

        engine.emitLog(isStdout: false, line: "padlink-share: released device 0-4294967295")
        let released = await waitUntil { model.attachedPeer == nil }
        XCTAssertTrue(released)
    }

    func testAccessoryStartFailureIsReportedWithoutStartingListener() async throws {
        let engine = FakeAccessoryEngine()
        engine.devices = [sampleDevice]
        engine.startError = PadLinkShareLaunchError.accessorySessionFailed(
            message: "cannot bind 192.168.1.20:3240: Address already in use"
        )
        let model = PadLinkShareModel(
            backend: PadLinkAccessoryBackend(engine: engine),
            addressProvider: { [self.sampleAddress] }
        )
        await model.refreshDevices()
        model.refreshAddresses()
        model.selectedControllerID = sampleDevice.busID
        model.selectedAddressID = sampleAddress.id

        model.startSharing()

        XCTAssertEqual(model.phase, .failed(message: "Could not start sharing: cannot bind 192.168.1.20:3240: Address already in use"))
        XCTAssertFalse(model.isSessionActive)
        XCTAssertTrue(model.diagnostics.contains { $0.text.contains("cannot bind 192.168.1.20:3240") })
    }
}
