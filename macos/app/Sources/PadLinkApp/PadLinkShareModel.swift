import Combine
import Foundation

struct PadLinkDiagnosticLine: Identifiable, Equatable {
    enum Source: Equatable {
        case command
        case standardOutput
        case standardError
        case app
    }

    let id: Int
    let source: Source
    let text: String
}

/// UI state for explicit device/address selection, Start/Stop and honest status.
@MainActor
final class PadLinkShareModel: ObservableObject {
    enum Phase: Equatable {
        case idle(note: String?)
        case starting
        case listening(endpoint: String)
        case stopping
        case failed(message: String)
    }

    @Published private(set) var controllers: [PadLinkController] = []
    @Published var selectedControllerID: String?
    @Published private(set) var addresses: [PadLinkLocalAddress] = []
    @Published var selectedAddressID: String?
    @Published private(set) var phase: Phase = .idle(note: nil)
    @Published private(set) var diagnostics: [PadLinkDiagnosticLine] = []
    @Published private(set) var permissionMessage: String?
    @Published private(set) var isRefreshingControllers = false
    @Published private(set) var controllerListError: String?
    @Published private(set) var controllerGuidance: String?
    @Published private(set) var attachedPeer: String?

    private let backend: any PadLinkShareBackend
    private let addressProvider: () -> [PadLinkLocalAddress]
    private var eventTask: Task<Void, Never>?
    private var nextDiagnosticID = 0
    private var firstHelperError: String?
    private var lastStopReason: String?

    init(
        backend: any PadLinkShareBackend,
        addressProvider: @escaping () -> [PadLinkLocalAddress] = PadLinkLocalAddress.current
    ) {
        self.backend = backend
        self.addressProvider = addressProvider
    }

    var backendDescription: String { backend.backendDescription }

    var selectedController: PadLinkController? {
        controllers.first { $0.id == selectedControllerID }
    }

    var selectedAddress: PadLinkLocalAddress? {
        addresses.first { $0.id == selectedAddressID }
    }

    var isSessionActive: Bool {
        switch phase {
        case .starting, .listening:
            true
        default:
            false
        }
    }

    var isStopping: Bool { phase == .stopping }

    var canChangeSelection: Bool { !isSessionActive && !isStopping }

    var canRefreshDevices: Bool { canChangeSelection && !isRefreshingControllers }

    var canRefreshAddresses: Bool { canChangeSelection }

    var canStart: Bool {
        canRefreshDevices && selectedController != nil && selectedAddress != nil
    }

    var canStop: Bool { isSessionActive }

    var showsStopButton: Bool { isSessionActive || isStopping }

    func refreshAddresses() {
        guard canRefreshAddresses else { return }
        let available = addressProvider()
        addresses = available
        if let selectedAddressID, !available.contains(where: { $0.id == selectedAddressID }) {
            self.selectedAddressID = nil
        }
    }

    func refreshDevices() async {
        guard canRefreshDevices else { return }
        isRefreshingControllers = true
        controllerListError = nil
        defer { isRefreshingControllers = false }

        do {
            let listed = try await backend.listControllers()
            controllers = listed
            controllerGuidance = backend.controllerGuidance
            if let selectedControllerID, !listed.contains(where: { $0.id == selectedControllerID }) {
                self.selectedControllerID = nil
            }
        } catch {
            controllers = []
            selectedControllerID = nil
            controllerGuidance = nil
            controllerListError = error.localizedDescription
        }
    }

    func startSharing() {
        guard let controller = selectedController, let address = selectedAddress, canStart else {
            return
        }
        permissionMessage = nil
        firstHelperError = nil
        lastStopReason = nil
        attachedPeer = nil
        phase = .starting

        let stream: AsyncStream<PadLinkShareEvent>
        do {
            stream = try backend.startShare(controller: controller, listenAddress: address)
        } catch {
            let message = error.localizedDescription
            appendDiagnostic(.app, message)
            phase = .failed(message: message)
            return
        }

        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.handle(event)
            }
        }
    }

    func stopSharing() {
        guard isSessionActive else { return }
        phase = .stopping
        backend.stopShare()
    }

    func shutdown() {
        backend.stopShare()
        eventTask?.cancel()
        eventTask = nil
    }

    private func handle(_ event: PadLinkShareEvent) {
        switch event {
        case .launching(let arguments):
            let command = ([backend.backendDescription] + arguments).joined(separator: " ")
            appendDiagnostic(.command, command)
        case .standardOutput(let line):
            appendDiagnostic(.standardOutput, line)
            if let endpoint = PadLinkShareDiagnostics.listeningEndpoint(in: line) {
                if phase != .stopping {
                    phase = .listening(endpoint: endpoint)
                }
            }
        case .standardError(let line):
            appendDiagnostic(
                PadLinkShareDiagnostics.isInformational(in: line) ? .standardOutput : .standardError,
                line
            )
            if let peer = PadLinkShareDiagnostics.attachedPeer(in: line) {
                attachedPeer = peer
                permissionMessage = nil
            }
            if line.contains("released device") || line.contains("accessory close=ok") {
                attachedPeer = nil
            }
            if let help = PadLinkShareDiagnostics.permissionHelp(in: line) {
                permissionMessage = help
            }
            if let reason = PadLinkShareDiagnostics.stopReason(in: line) {
                lastStopReason = reason
            }
            if firstHelperError == nil, let error = PadLinkShareDiagnostics.firstError(in: line) {
                firstHelperError = error
            }
        case .exited(let exit):
            appendDiagnostic(.app, Self.exitDescription(exit))
            handleExit(exit)
        }
    }

    private func handleExit(_ exit: PadLinkShareExit) {
        eventTask = nil
        attachedPeer = nil
        let wasStopping = phase == .stopping
        let wasActive = isSessionActive

        if wasStopping {
            phase = .idle(note: "Stopped. Nothing is being shared.")
            return
        }

        switch exit {
        case .exited(let code) where code == 0:
            if let reason = lastStopReason {
                switch reason {
                case "device unplugged":
                    controllers.removeAll { $0.id == selectedControllerID }
                    selectedControllerID = nil
                    phase = .idle(note: "Sharing stopped because the controller was unplugged.")
                case "signal":
                    phase = .idle(note: "Sharing stopped after the helper received a signal.")
                case "listener failed":
                    phase = .failed(message: "Sharing stopped because the listener failed.")
                default:
                    phase = .idle(note: "Sharing stopped (\(reason)).")
                }
            } else if wasActive {
                phase = .failed(message: "The Share engine exited unexpectedly. Check Diagnostics.")
            } else {
                phase = .failed(message: "The Share engine exited before it started listening. Check Diagnostics.")
            }
        case .exited(let code):
            phase = .failed(message: firstHelperError ?? "The Share engine exited with code \(code).")
        case .signaled(let signal):
            phase = .failed(message: "The Share engine was terminated by signal \(signal).")
        }
    }

    private func appendDiagnostic(_ source: PadLinkDiagnosticLine.Source, _ text: String) {
        diagnostics.append(
            PadLinkDiagnosticLine(id: nextDiagnosticID, source: source, text: text)
        )
        nextDiagnosticID += 1
        if diagnostics.count > 400 {
            diagnostics.removeFirst(diagnostics.count - 400)
        }
    }

    private static func exitDescription(_ exit: PadLinkShareExit) -> String {
        switch exit {
        case .exited(let code):
            "Share engine exited with code \(code)."
        case .signaled(let signal):
            "Share engine was terminated by signal \(signal)."
        }
    }
}
