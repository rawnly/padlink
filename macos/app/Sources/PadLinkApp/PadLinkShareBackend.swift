import Foundation

/// Events emitted by the running Share backend.
enum PadLinkShareEvent: Sendable, Equatable {
    case launching(arguments: [String])
    case standardOutput(String)
    case standardError(String)
    case exited(PadLinkShareExit)
}

enum PadLinkShareExit: Sendable, Equatable {
    case exited(code: Int32)
    case signaled(Int32)
}

/// The UI talks only to this interface so the in-process AccessoryAccess engine and the
/// development CLI preview can be swapped without changing the view/model.
@MainActor
protocol PadLinkShareBackend: AnyObject {
    var backendDescription: String { get }
    /// Optional actionable text shown when the backend lists no controllers (assignment/entitlement help).
    var controllerGuidance: String? { get }
    func listControllers() async throws -> [PadLinkController]
    func startShare(
        controller: PadLinkController,
        listenAddress: PadLinkLocalAddress
    ) throws -> AsyncStream<PadLinkShareEvent>
    func stopShare()
}

extension PadLinkShareBackend {
    var controllerGuidance: String? { nil }
}

enum PadLinkShareLaunchError: LocalizedError, Equatable, Sendable {
    case bundledExecutableMissing(expectedPath: String)
    case bundledExecutableNotExecutable(path: String)
    case listFailed(exitCode: Int32, message: String)
    case launchFailed(message: String)
    case alreadySharing
    case missingRegistryID
    case accessoryRegistrationFailed(message: String)
    case accessorySessionFailed(message: String)

    var errorDescription: String? {
        switch self {
        case .bundledExecutableMissing(let expectedPath):
            "The bundled padlink-share helper was not found at \(expectedPath). PadLink Share only uses the copy inside its app bundle and does not fall back to Homebrew or other paths. Rebuild or reinstall the app."
        case .bundledExecutableNotExecutable(let path):
            "The bundled padlink-share helper at \(path) is not executable. Rebuild the app bundle."
        case .listFailed(let exitCode, let message):
            message.isEmpty
                ? "Could not list controllers: padlink-share exited with code \(exitCode)."
                : "Could not list controllers: \(message)"
        case .launchFailed(let message):
            "The bundled padlink-share helper could not start: \(message)"
        case .alreadySharing:
            "A share session is already running."
        case .missingRegistryID:
            "The selected controller has no AccessoryAccess registry ID. Refresh and select the assigned controller again."
        case .accessoryRegistrationFailed(let message):
            message.isEmpty
                ? "Could not register with AccessoryAccess. Make sure the app is signed with the Claim USB Accessory capability (com.apple.developer.accessory-access.usb), App Sandbox with device.usb, and a matching provisioning profile; then assign the controller from the menu bar Virtual Machine Accessories menu."
                : message
        case .accessorySessionFailed(let message):
            message.isEmpty
                ? "Could not start the in-app USB/IP listener."
                : "Could not start sharing: \(message)"
        }
    }
}
