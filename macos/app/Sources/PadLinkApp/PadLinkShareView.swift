import AppKit
import SwiftUI

struct PadLinkShareView: View {
    @ObservedObject var model: PadLinkShareModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                deviceSection
                addressSection
                controlSection
                if let permissionMessage = model.permissionMessage {
                    permissionCard(permissionMessage)
                }
                diagnosticsSection
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 760)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshAddresses()
            if model.canRefreshDevices {
                Task { await model.refreshDevices() }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("PadLink Share")
                    .font(.title2.weight(.semibold))
                Text("Share a Steam Controller with a Windows PC over LAN or Tailscale.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            Text("AccessoryAccess")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: Capsule())
        }
    }

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Controller", systemImage: "gamecontroller")
                    .font(.headline)
                Spacer()
                if model.isRefreshingControllers {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    Task { await model.refreshDevices() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(!model.canRefreshDevices)
            }

            if let error = model.controllerListError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.controllers.isEmpty {
                Text(model.controllerGuidance ?? "No supported controller found. Connect a Steam Controller, Wireless Receiver, or Puck.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 4) {
                    ForEach(model.controllers) { controller in
                        PadLinkChoiceRow(
                            isSelected: model.selectedControllerID == controller.id,
                            title: controller.displayName,
                            subtitle: "\(controller.busID) · \(controller.usbID)",
                            isEnabled: model.canChangeSelection
                        ) {
                            model.selectedControllerID = controller.id
                        }
                    }
                }
            }

            Text("Assign the controller to PadLink from the menu bar Virtual Machine Accessories menu, then pick it explicitly here; PadLink never selects one automatically. Listing reads descriptors only and does not open or claim the controller.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padLinkCard()
    }

    private var addressSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Listen address", systemImage: "network")
                    .font(.headline)
                Spacer()
                Button {
                    model.refreshAddresses()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(!model.canRefreshAddresses)
            }

            if model.addresses.isEmpty {
                Text("No eligible local IPv4 address found. Connect Wi-Fi, Ethernet, or Tailscale and refresh.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 4) {
                    ForEach(model.addresses) { address in
                        PadLinkChoiceRow(
                            isSelected: model.selectedAddressID == address.id,
                            title: address.address,
                            subtitle: address.detail,
                            isEnabled: model.canChangeSelection
                        ) {
                            model.selectedAddressID = address.id
                        }
                    }
                }
            }

            Text("Only IPv4 addresses assigned to this Mac in local network, Tailscale (100.64/10), link-local, or loopback ranges are listed. 0.0.0.0 is never allowed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padLinkCard()
    }

    private var controlSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: statusSymbol)
                    .font(.title3)
                    .foregroundStyle(statusColor)
                    .frame(width: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(statusTitle)
                        .font(.headline)
                    Text(statusDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                if model.showsStopButton {
                    Button(role: .destructive) {
                        model.stopSharing()
                    } label: {
                        Label("Stop Sharing", systemImage: "stop.fill")
                            .frame(minWidth: 124)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(nsColor: .systemRed))
                    .controlSize(.large)
                    .disabled(model.isStopping)
                } else {
                    Button {
                        model.startSharing()
                    } label: {
                        Label("Start Sharing", systemImage: "play.fill")
                            .frame(minWidth: 124)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.canStart)

                    if !model.canStart {
                        Text(startHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }

            Text("Start opens the USB/IP listener. The selected controller is opened through AccessoryAccess only when a Windows PC attaches. This is not proof that Windows attached or that Steam recognized the controller.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padLinkCard()
    }

    private func permissionCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Controller access needs attention")
                    .font(.headline)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .systemOrange).opacity(0.12),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .systemOrange).opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Diagnostics", systemImage: "terminal")
                .font(.headline)

            VStack(alignment: .leading, spacing: 3) {
                Text("Backend")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(model.backendDescription)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            if model.diagnostics.isEmpty {
                Text("No backend output yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
                    .frame(height: 120)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
                    )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(model.diagnostics) { line in
                                diagnosticRow(line)
                                    .id(line.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(height: 160)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
                    )
                    .onChange(of: model.diagnostics.last?.id) { _, lastID in
                        if let lastID {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padLinkCard()
    }

    private func diagnosticRow(_ line: PadLinkDiagnosticLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(diagnosticLabel(for: line.source))
                .font(.caption2.monospaced().weight(.medium))
                .foregroundStyle(diagnosticLabelColor(for: line.source))
                .frame(width: 28, alignment: .leading)
            Text(line.text)
                .font(.caption.monospaced())
                .foregroundStyle(
                    line.source == .standardError ? Color(nsColor: .systemOrange) : Color.primary
                )
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func diagnosticLabel(for source: PadLinkDiagnosticLine.Source) -> String {
        switch source {
        case .command:
            "$"
        case .standardOutput:
            "out"
        case .standardError:
            "err"
        case .app:
            "app"
        }
    }

    private func diagnosticLabelColor(for source: PadLinkDiagnosticLine.Source) -> Color {
        switch source {
        case .command:
            .accentColor
        case .standardOutput, .app:
            Color(nsColor: .secondaryLabelColor)
        case .standardError:
            Color(nsColor: .systemOrange)
        }
    }

    private var statusSymbol: String {
        switch model.phase {
        case .idle:
            "circle.dashed"
        case .starting:
            "hourglass"
        case .listening:
            "antenna.radiowaves.left.and.right"
        case .stopping:
            "hourglass"
        case .failed:
            "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle:
            Color(nsColor: .secondaryLabelColor)
        case .starting, .stopping:
            Color(nsColor: .systemOrange)
        case .listening:
            Color(nsColor: .systemGreen)
        case .failed:
            Color(nsColor: .systemRed)
        }
    }

    private var statusTitle: String {
        switch model.phase {
        case .idle, .failed:
            "Not sharing"
        case .starting:
            "Starting in-app share…"
        case .listening(let endpoint):
            if let peer = model.attachedPeer {
                "Sharing with \(peer)"
            } else {
                "Listening on \(endpoint)"
            }
        case .stopping:
            "Stopping…"
        }
    }

    private var statusDetail: String {
        switch model.phase {
        case .idle(let note):
            note
        case .starting:
            "Opening the listener for the in-app AccessoryAccess backend."
        case .listening:
            if let peer = model.attachedPeer {
                "\(peer) attached the controller. Keep the Windows app open; Stop Sharing releases it back to this Mac."
            } else {
                "Waiting for a Windows PC to import. The controller is opened and claimed on the first import; startup is not proof that Windows attached or that Steam recognized it."
            }
        case .stopping:
            "Closing the listener and releasing the controller."
        case .failed(let message):
            message
        }
    }

    private var startHint: String {
        if model.selectedController == nil && model.selectedAddress == nil {
            return "Select a controller and a listen address to start."
        }
        if model.selectedController == nil {
            return "Select a controller to start."
        }
        if model.selectedAddress == nil {
            return "Select a listen address to start."
        }
        return ""
    }
}

private struct PadLinkChoiceRow: View {
    let isSelected: Bool
    let title: String
    let subtitle: String
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(
                        isSelected ? Color.accentColor : Color(nsColor: .secondaryLabelColor)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .environment(\.isEnabled, true)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.65)
        .accessibilityLabel("\(title), \(subtitle)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PadLinkCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
            )
    }
}

private extension View {
    func padLinkCard() -> some View {
        modifier(PadLinkCardModifier())
    }
}
