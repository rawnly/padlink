import SwiftUI

struct PadLinkControllerArtwork: View {
    private static let controller: NSImage? = {
        #if SWIFT_PACKAGE
        let resources: Bundle = Bundle.main.bundleURL.pathExtension == "app" ? .main : .module
        #else
        let resources = Bundle.main
        #endif
        return resources.url(forResource: "SteamController", withExtension: "png").flatMap(NSImage.init(contentsOf:))
    }()

    var body: some View {
        if let controller = Self.controller {
            Image(nsImage: controller)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .shadow(color: .black.opacity(0.18), radius: 5, y: 4)
                .accessibilityHidden(true)
        }
    }
}
