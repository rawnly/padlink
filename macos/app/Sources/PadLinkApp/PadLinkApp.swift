import AppKit
import SwiftUI

@main
struct PadLinkApp: App {
    @NSApplicationDelegateAdaptor(PadLinkApplicationDelegate.self) private var appDelegate
    @StateObject private var model: PadLinkShareModel

    init() {
        _model = StateObject(wrappedValue: PadLinkShareModel(backend: PadLinkAccessoryBackend()))
    }

    var body: some Scene {
        Window("PadLink Share", id: "padlink-share") {
            PadLinkShareView(model: model)
                .task {
                    await model.refreshDevices()
                    model.refreshAddresses()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.shutdown()
                }
                .onDisappear {
                    model.shutdown()
                }
        }
        .defaultSize(width: 580, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
final class PadLinkApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
