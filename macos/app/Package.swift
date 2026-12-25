// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PadLinkApp",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "PadLinkApp", targets: ["PadLinkApp"]),
        .library(name: "PadLinkShareEngine", targets: ["PadLinkShareAccessory", "PadLinkShareCore"])
    ],
    targets: [
        .target(
            name: "PadLinkShareCore",
            path: "Sources/PadLinkShareEngine/Core",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PadLinkShareAccessory",
            dependencies: ["PadLinkShareCore"],
            path: "Sources/PadLinkShareEngine/Accessory",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fobjc-arc"])
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("AccessoryAccess"),
                .linkedFramework("IOUSBHost"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "PadLinkApp",
            dependencies: ["PadLinkShareAccessory"],
            path: "Sources/PadLinkApp",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "PadLinkAppTests",
            dependencies: ["PadLinkApp", "PadLinkShareAccessory", "PadLinkShareCore"],
            path: "Tests/PadLinkAppTests"
        )
    ]
)
