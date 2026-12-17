// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BareMinimac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BareMinimac", targets: ["BareMinimac"]),
        .executable(name: "bareminimac-cli", targets: ["bareminimac-cli"]),
    ],
    targets: [
        .target(
            name: "BareMinimacCore",
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("AppKit")]
        ),
        .executableTarget(name: "BareMinimac", dependencies: ["BareMinimacCore"]),
        .executableTarget(name: "bareminimac-cli", dependencies: ["BareMinimacCore"]),
        .testTarget(name: "BareMinimacCoreTests", dependencies: ["BareMinimacCore"]),
    ]
)
