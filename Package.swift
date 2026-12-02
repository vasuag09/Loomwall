// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Loomwall",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Loomwall",
            path: "Sources/Loomwall",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "LoomwallTests",
            dependencies: ["Loomwall"],
            path: "Tests/LoomwallTests"
        ),
    ]
)
