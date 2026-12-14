// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ProcessX",
    // macOS 26: Liquid Glass (.glassEffect / GlassEffectContainer / .buttonStyle(.glass))
    platforms: [.macOS(.v26)],
    targets: [
        .target(
            name: "ProcessXShims",
            path: "Sources/ProcessXShims"
        ),
        .executableTarget(
            name: "ProcessX",
            dependencies: ["ProcessXShims"],
            path: "Sources/ProcessX",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
