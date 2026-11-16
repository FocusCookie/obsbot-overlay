// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ObsbotOverlay",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ObsbotOverlay", targets: ["ObsbotOverlay"]),
        .executable(name: "obsbot", targets: ["obsbot"]),
    ],
    targets: [
        // Thin C shim over IOUSBLib: USB control transfers on endpoint 0, no device open.
        .target(name: "CUSB", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        // Protocol + device + camera controller (no UI).
        .target(name: "ObsbotKit", dependencies: ["CUSB"]),
        // The menu-bar agent app with the overlay.
        .executableTarget(name: "ObsbotOverlay", dependencies: ["ObsbotKit"],
                          linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("AVFoundation")]),
        // Command-line tool on the same code, for testing and scripting.
        .executableTarget(name: "obsbot", dependencies: ["ObsbotKit"]),
        .testTarget(name: "ObsbotKitTests", dependencies: ["ObsbotKit"]),
    ],
    swiftLanguageModes: [.v5]
)
