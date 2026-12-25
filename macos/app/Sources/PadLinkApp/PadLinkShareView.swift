import Security
import SwiftUI

struct PadLinkShareView: View {
    @ObservedObject var model: PadLinkShareModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDetails = false

    private var connections: PadLinkConnectionOptions { PadLinkConnectionOptions(model.addresses) }
    private var connected: Bool { model.attachedPeer != nil && !model.isStopping }
    private var needsDevice: Bool { model.controllers.isEmpty && !model.showsStopButton }

    private static let hasUSBAccess: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.accessory-access.usb" as CFString, nil) as? Bool == true
    }()

    private var missingAccess: Bool { model.controllerListError != nil && !Self.hasUSBAccess }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            PadLinkControllerArtwork()
                .frame(width: 180, height: 116)
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 21, weight: .semibold))
                if connected {
                    Label("Connected to Windows", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.headline)
                } else {
                    Text(instruction)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: connected)

            Spacer(minLength: 0)
            if !needsDevice {
                selections
            }
            if !missingAccess {
                primaryAction
                    .controlSize(.extraLarge)
                    .buttonStyle(.borderedProminent)
            }
            Button(showsError ? "View error details" : "Connection details") {
                showsDetails = true
            }
            .buttonStyle(.link)
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                PadLinkDetails(model: model, refresh: refresh)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .frame(minWidth: 380, idealWidth: 420, maxWidth: 520, minHeight: 440, idealHeight: 470)
        .background(.regularMaterial)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        model.refreshAddresses()
        if model.canRefreshDevices {
            Task { await model.refreshDevices() }
        }
    }

    private var selections: some View {
        VStack(spacing: 10) {
            if !model.showsStopButton {
                row("Controller") {
                    Picker("Controller", selection: $model.selectedControllerID) {
                        Text("Choose a controller").tag(String?.none)
                        ForEach(model.controllers) { device in
                            Text(controllerName(device)).tag(Optional(device.id))
                        }
                    }
                }
                Divider()
                row("Connection") {
                    Picker("Connection", selection: $model.selectedAddressID) {
                        Text("Choose a network").tag(String?.none)
                        ForEach(connections.primary) { address in
                            Text(connections.title(for: address)).tag(Optional(address.id))
                        }
                        if !connections.advanced.isEmpty {
                            Section("Advanced") {
                                ForEach(connections.advanced) { address in
                                    Text(connections.title(for: address)).tag(Optional(address.id))
                                }
                            }
                        }
                    }
                    .disabled(model.addresses.isEmpty)
                }
            } else if let address = model.selectedAddress {
                HStack {
                    Text("Connection").foregroundStyle(.secondary)
                    Spacer()
                    Text(connections.title(for: address))
                }
            }
        }
        .controlSize(.large)
        .padding(14)
        .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(label).frame(width: 82, alignment: .leading).accessibilityHidden(true)
            content().labelsHidden().frame(maxWidth: .infinity)
        }
    }

    private func controllerName(_ device: PadLinkController) -> String {
        let sameKind = model.controllers.filter { $0.kind == device.kind }
        return sameKind.count > 1 ? "\(device.displayName) · \(device.busID)" : device.displayName
    }

    @ViewBuilder private var primaryAction: some View {
        if model.showsStopButton {
            Button(role: .destructive, action: model.stopSharing) {
                Text(model.isStopping ? "Stopping…" : "Stop Sharing").frame(maxWidth: .infinity)
            }
            .tint(.red)
            .disabled(model.isStopping)
        } else if needsDevice || model.addresses.isEmpty {
            Button(action: refresh) {
                Text(model.isRefreshingControllers ? "Checking…" : "Check Again").frame(maxWidth: .infinity)
            }
            .disabled(!model.canRefreshDevices)
        } else {
            Button(action: model.startSharing) {
                Text("Start Sharing").frame(maxWidth: .infinity)
            }
            .disabled(!model.canStart)
        }
    }

    private var showsError: Bool {
        if case .failed = model.phase { return true }
        return model.controllerListError != nil || model.permissionMessage != nil
    }

    private var title: String {
        if needsDevice {
            if model.isRefreshingControllers { return "Looking for a controller…" }
            if missingAccess { return "This build can’t use USB" }
            if model.controllerListError != nil { return "Controller access unavailable" }
            return "Connect your controller"
        }
        if case .failed = model.phase { return "Sharing failed" }
        return model.selectedController?.displayName ?? "Share a controller"
    }

    private var instruction: String {
        switch model.phase {
        case .starting: return "Getting your controller ready…"
        case .stopping: return "Returning the controller to this Mac…"
        case .listening:
            if model.permissionMessage != nil {
                return "Stop sharing, close other apps using the controller and assign it to PadLink again."
            }
            if model.selectedAddress?.scope == .loopback { return "Only apps on this Mac can connect." }
            return "Waiting for your PC. Open PadLink on Windows and select this Mac."
        case .idle, .failed:
            if needsDevice {
                if model.isRefreshingControllers { return "Checking this Mac for a Steam Controller." }
                if missingAccess {
                    return "Open the signed version of PadLink with USB access. Reconnecting your controller won’t fix this build."
                }
                if model.controllerListError != nil {
                    return "PadLink couldn’t reach the Mac’s USB service. Reconnect your controller and try again."
                }
                return "Plug in a Steam Controller, receiver or Puck. In the menu bar, open Virtual Machine Accessories and assign it to PadLink."
            }
            if model.addresses.isEmpty { return "Connect this Mac to Wi-Fi, Ethernet or Tailscale, then check again." }
            if case .failed = model.phase { return "Check your controller and network, then try again. Open the error details for more information." }
            if connections.primary.isEmpty && model.selectedAddress == nil {
                return "No local network or Tailscale connection found. Connect to a network, then refresh in Connection details."
            }
            if model.selectedController == nil { return "Choose the controller you want to use on your Windows PC." }
            guard let address = model.selectedAddress else {
                return "Use Local network if both devices are on the same network, or Tailscale if they’re apart."
            }
            if address.scope == .loopback { return "This Mac only. Your Windows PC won’t be able to connect." }
            return "Ready to share. Start here, then open PadLink on your Windows PC."
        }
    }
}

private struct PadLinkDetails: View {
    @ObservedObject var model: PadLinkShareModel
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Connection details").font(.headline)
                Spacer()
                if model.canChangeSelection && !model.controllers.isEmpty {
                    Button("Refresh", action: refresh).disabled(!model.canRefreshDevices)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let controller = model.selectedController {
                        Text("\(controller.displayName) · \(controller.busID) · \(controller.usbID)")
                    }
                    if let address = model.selectedAddress {
                        Text("\(address.address) · \(address.detail)")
                    }
                    if case .listening(let endpoint) = model.phase { Text("Listening on \(endpoint)") }
                    if let peer = model.attachedPeer { Text("Connected PC: \(peer)") }
                    if case .failed(let message) = model.phase { Text(message) }
                    if case .idle(let note) = model.phase, let note { Text(note) }
                    if let message = model.controllerListError ?? model.permissionMessage ?? (model.controllers.isEmpty ? model.controllerGuidance : nil) {
                        Text(message)
                    }
                    Divider()
                    Text("Diagnostics").font(.headline)
                    Text(model.backendDescription).foregroundStyle(.secondary)
                    Link("Controller render adapted from Valve’s CAD © 2026 Valve Corporation",
                         destination: URL(string: "https://gitlab.steamos.cloud/SteamHardware/SteamController")!)
                    Link("Artwork license: CC BY-NC-SA 4.0",
                         destination: URL(string: "https://creativecommons.org/licenses/by-nc-sa/4.0/")!)
                    ForEach(model.diagnostics.reversed()) { line in
                        Text(line.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(line.source == .standardError ? Color.orange : Color.primary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(height: 220)
        }
        .padding(18)
        .frame(width: 350)
    }
}
