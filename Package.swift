// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MouseAnchor",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "MouseAnchor",
            path: "Sources/MouseAnchor",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ColorSync"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
