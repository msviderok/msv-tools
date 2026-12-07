// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "outage-warn",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "outage-warn", targets: ["OutageWarn"])],
    targets: [
        .target(name: "OutageCore"),
        .executableTarget(
            name: "OutageWarn",
            dependencies: ["OutageCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "OutageCoreTests",
            dependencies: ["OutageCore"],
            resources: [.copy("Fixtures")]
        )
    ]
)
