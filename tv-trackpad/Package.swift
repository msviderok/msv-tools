// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TVTrackpad",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TVTrackpad", targets: ["TVTrackpad"])
    ],
    targets: [
        .executableTarget(
            name: "TVTrackpad",
            path: "Sources/TVTrackpad",
            resources: [
                .copy("Web")
            ],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("IOKit"),
                .linkedFramework("Network"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("AppKit")
            ]
        )
    ]
)
