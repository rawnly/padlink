import Foundation
import PadLinkShareAccessory

/// Descriptor-derived identity of one assigned allowlisted accessory.
struct PadLinkAccessoryDevice: Equatable, Sendable {
    let registryID: UInt64
    let busID: String
    let vendorID: UInt16
    let productID: UInt16
    let kind: PadLinkController.Kind
    let interfaceCount: Int
    let configured: Bool

    var controller: PadLinkController {
        PadLinkController(
            busID: busID,
            vendorID: vendorID,
            productID: productID,
            kind: kind,
            registryID: registryID,
            interfaceCount: interfaceCount,
            configured: configured
        )
    }
}

/// A running Share session handle. Implementations must tolerate requestStop/destroy
/// arriving on arbitrary queues; destroy must be called after the exit callback fires.
protocol PadLinkAccessorySessionHandle: AnyObject, Sendable {
    func requestStop()
    func destroy()
}

/// Injectable seam around AccessoryAccess + the in-process USB/IP session so the UI
/// adapter can be tested without calling AccessoryAccess or binding a socket.
@MainActor
protocol PadLinkAccessoryEngine: AnyObject {
    var backendDescription: String { get }
    var controllerGuidance: String? { get }
    func listAccessories() async throws -> [PadLinkAccessoryDevice]
    func startSession(
        device: PadLinkAccessoryDevice,
        listenAddress: PadLinkLocalAddress,
        shareName: String,
        log: @escaping @Sendable (Bool, String) -> Void,
        exit: @escaping @Sendable (Int32) -> Void
    ) throws -> PadLinkAccessorySessionHandle
}

final class PadLinkSystemAccessorySessionHandle: PadLinkAccessorySessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var session: PadLinkAccessorySession?

    init(session: PadLinkAccessorySession) {
        self.session = session
    }

    func requestStop() {
        lock.lock()
        let current = session
        lock.unlock()
        current?.requestStop()
    }

    func destroy() {
        lock.lock()
        let current = session
        session = nil
        lock.unlock()
        current?.destroy()
    }
}

/// Default engine: registers the AccessoryAccess listener for the three allowlisted
/// VID:PIDs and starts the in-process C USB/IP server + IOUSBHost backend.
@MainActor
final class PadLinkSystemAccessoryEngine: PadLinkAccessoryEngine {
    static let sharePort: Int32 = 3240
    static let defaultShareName = "PadLink Mac"

    let backendDescription = "In-app AccessoryAccess + IOUSBHost USB/IP engine"
    let controllerGuidance: String? =
        "No assigned controller found. Connect a Steam Controller, then assign it to PadLink from the menu bar Virtual Machine Accessories menu. If the menu never appears or registration is denied, the app must be signed with the Claim USB Accessory capability (com.apple.developer.accessory-access.usb), App Sandbox + device.usb, and a matching provisioning profile."

    func listAccessories() async throws -> [PadLinkAccessoryDevice] {
        try await withCheckedThrowingContinuation { continuation in
            PadLinkAccessoryManager.shared.registerListener { snapshots, error in
                if let error {
                    continuation.resume(
                        throwing: PadLinkShareLaunchError.accessoryRegistrationFailed(
                            message: error.localizedDescription
                        )
                    )
                    return
                }
                let devices = snapshots.compactMap(Self.device(from:))
                continuation.resume(returning: devices)
            }
        }
    }

    func startSession(
        device: PadLinkAccessoryDevice,
        listenAddress: PadLinkLocalAddress,
        shareName: String,
        log: @escaping @Sendable (Bool, String) -> Void,
        exit: @escaping @Sendable (Int32) -> Void
    ) throws -> PadLinkAccessorySessionHandle {
        let session: PadLinkAccessorySession
        do {
            session = try PadLinkAccessorySession(
                registryID: device.registryID,
                busID: device.busID,
                listenAddress: listenAddress.address,
                port: Self.sharePort,
                shareName: shareName.isEmpty ? Self.defaultShareName : shareName,
                logHandler: Self.makeLogHandler(log),
                exitHandler: Self.makeExitHandler(exit)
            )
        } catch {
            throw PadLinkShareLaunchError.accessorySessionFailed(
                message: error.localizedDescription
            )
        }
        return PadLinkSystemAccessorySessionHandle(session: session)
    }

    nonisolated private static func makeLogHandler(
        _ log: @escaping @Sendable (Bool, String) -> Void
    ) -> @Sendable (Bool, String) -> Void {
        { isStdout, line in log(isStdout, line) }
    }

    nonisolated private static func makeExitHandler(
        _ exit: @escaping @Sendable (Int32) -> Void
    ) -> @Sendable (Int32) -> Void {
        { status in exit(status) }
    }

    nonisolated private static func device(from snapshot: PadLinkAccessorySnapshot) -> PadLinkAccessoryDevice? {
        guard snapshot.vendorID == 0x28DE else { return nil }
        let kind: PadLinkController.Kind
        switch snapshot.productID {
        case 0x1102:
            kind = .wired
        case 0x1142:
            kind = .wirelessReceiver
        case 0x1304:
            kind = .puck
        default:
            return nil
        }
        return PadLinkAccessoryDevice(
            registryID: snapshot.registryID,
            busID: snapshot.busID,
            vendorID: snapshot.vendorID,
            productID: snapshot.productID,
            kind: kind,
            interfaceCount: Int(snapshot.interfaceCount),
            configured: snapshot.isConfigured
        )
    }
}

/// Owns a session handle across the main actor and the C session exit thread.
/// Exit callbacks dispatch destroy to a background queue so the C server thread can
/// return before destroy joins it.
final class PadLinkActiveSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: PadLinkAccessorySessionHandle?
    private var destroyRequested = false

    func setHandle(_ newHandle: PadLinkAccessorySessionHandle) {
        lock.lock()
        if destroyRequested {
            lock.unlock()
            DispatchQueue.global(qos: .utility).async {
                newHandle.destroy()
            }
            return
        }
        handle = newHandle
        lock.unlock()
    }

    func requestStop() {
        lock.lock()
        let current = handle
        lock.unlock()
        current?.requestStop()
    }

    func destroyAsync() {
        DispatchQueue.global(qos: .utility).async { [self] in
            destroyNow()
        }
    }

    private func destroyNow() {
        lock.lock()
        if let current = handle {
            handle = nil
            lock.unlock()
            current.destroy()
        } else {
            destroyRequested = true
            lock.unlock()
        }
    }
}

@MainActor
final class PadLinkAccessoryBackend: PadLinkShareBackend {
    let engine: any PadLinkAccessoryEngine
    private var activeSession: PadLinkActiveSessionBox?
    private var sessionGeneration: UInt64 = 0
    private let shareName: String

    init(
        engine: any PadLinkAccessoryEngine = PadLinkSystemAccessoryEngine(),
        shareName: String = PadLinkSystemAccessoryEngine.defaultShareName
    ) {
        self.engine = engine
        self.shareName = shareName
    }

    var backendDescription: String { engine.backendDescription }
    var controllerGuidance: String? { engine.controllerGuidance }

    func listControllers() async throws -> [PadLinkController] {
        let devices = try await engine.listAccessories()
        return devices.map(\.controller)
    }

    func startShare(
        controller: PadLinkController,
        listenAddress: PadLinkLocalAddress
    ) throws -> AsyncStream<PadLinkShareEvent> {
        guard activeSession == nil else {
            throw PadLinkShareLaunchError.alreadySharing
        }
        guard let registryID = controller.registryID else {
            throw PadLinkShareLaunchError.missingRegistryID
        }
        let device = PadLinkAccessoryDevice(
            registryID: registryID,
            busID: controller.busID,
            vendorID: controller.vendorID,
            productID: controller.productID,
            kind: controller.kind,
            interfaceCount: controller.interfaceCount ?? 0,
            configured: controller.configured ?? true
        )
        let (stream, continuation) = AsyncStream<PadLinkShareEvent>.makeStream()
        let box = PadLinkActiveSessionBox()
        sessionGeneration &+= 1
        let generation = sessionGeneration
        let arguments = [
            "start",
            "--device", controller.busID,
            "--listen", listenAddress.address,
            "--port", "\(PadLinkSystemAccessoryEngine.sharePort)",
        ]
        continuation.yield(.launching(arguments: arguments))

        do {
            let handle = try engine.startSession(
                device: device,
                listenAddress: listenAddress,
                shareName: shareName,
                log: Self.makeLogCallback(continuation: continuation),
                exit: Self.makeExitCallback(
                    continuation: continuation,
                    generation: generation,
                    box: box,
                    sessionDidExit: { [weak self] generation in
                        Task { @MainActor [weak self] in
                            self?.sessionDidExit(generation: generation)
                        }
                    }
                )
            )
            activeSession = box
            box.setHandle(handle)
            return stream
        } catch {
            continuation.finish()
            throw error
        }
    }

    nonisolated private static func makeLogCallback(
        continuation: AsyncStream<PadLinkShareEvent>.Continuation
    ) -> @Sendable (Bool, String) -> Void {
        { isStdout, line in
            continuation.yield(isStdout ? .standardOutput(line) : .standardError(line))
        }
    }

    nonisolated private static func makeExitCallback(
        continuation: AsyncStream<PadLinkShareEvent>.Continuation,
        generation: UInt64,
        box: PadLinkActiveSessionBox,
        sessionDidExit: @escaping @Sendable (UInt64) -> Void
    ) -> @Sendable (Int32) -> Void {
        { status in
            sessionDidExit(generation)
            continuation.yield(.exited(.exited(code: status)))
            continuation.finish()
            box.destroyAsync()
        }
    }

    func stopShare() {
        activeSession?.requestStop()
    }

    private func sessionDidExit(generation: UInt64) {
        guard generation == sessionGeneration else { return }
        activeSession = nil
    }
}
