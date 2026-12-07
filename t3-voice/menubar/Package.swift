// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "T3VoiceMenuBar",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "T3VoiceMenuBar",
            path: "Sources",
            swiftSettings: [
                .defaultIsolation(MainActor.self)
            ]
        )
    ]
)
