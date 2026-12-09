// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "pulse",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ProductIdentity", targets: ["ProductIdentity"]),
        .library(name: "SMCCore", targets: ["SMCCore"]),
        .library(name: "PolicyEngine", targets: ["PolicyEngine"]),
        .library(name: "PulseProtocol", targets: ["PulseProtocol"]),
        .library(name: "PulseClient", targets: ["PulseClient"]),
        .executable(name: "pulsed", targets: ["pulsed"]),
        .executable(name: "pulse", targets: ["pulse"]),
        .executable(name: "pulse-launcher", targets: ["pulse-launcher"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.6.0")
    ],
    targets: [
        .target(name: "ProductIdentity"),
        // The stable launcher Pulse.app registers with SMAppService. No dependency
        // but the system: scripts/signing/build-launcher.sh compiles these files
        // (and ProductIdentity.swift) directly into the committed binary.
        .target(name: "PulseLauncherCore"),
        .executableTarget(
            name: "pulse-launcher",
            dependencies: ["PulseLauncherCore", "ProductIdentity"]
        ),
        .target(
            name: "SMCCore",
            dependencies: ["ProductIdentity"],
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        .target(name: "PolicyEngine", dependencies: ["ProductIdentity"]),
        .target(
            name: "PulseProtocol",
            dependencies: ["ProductIdentity", "PolicyEngine"]
        ),
        .target(
            name: "PulseClient",
            dependencies: ["ProductIdentity", "PulseProtocol", "PolicyEngine"],
            linkerSettings: [
                // The stress test's GPU load (PulseStress.swift).
                .linkedFramework("Metal")
            ]
        ),
        .target(
            name: "PulseDaemonCore",
            dependencies: [
                "ProductIdentity",
                "SMCCore",
                "PolicyEngine",
                "PulseProtocol",
                .product(name: "TOMLKit", package: "TOMLKit")
            ],
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "pulsed",
            dependencies: [
                "PulseDaemonCore",
                "PulseProtocol"
            ]
        ),
        .executableTarget(
            name: "pulse",
            dependencies: [
                "ProductIdentity",
                "SMCCore",
                "PolicyEngine",
                "PulseProtocol",
                "PulseClient",
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        ),
        .testTarget(
            name: "PulseLauncherCoreTests",
            dependencies: ["PulseLauncherCore"]
        ),
        .testTarget(
            name: "SMCCoreTests",
            dependencies: ["SMCCore"]
        ),
        .testTarget(
            name: "PolicyEngineTests",
            dependencies: ["PolicyEngine"]
        ),
        .testTarget(
            name: "PulseProtocolTests",
            dependencies: ["PulseProtocol"]
        ),
        .testTarget(
            name: "PulseClientTests",
            dependencies: ["PulseClient", "PulseProtocol"]
        ),
        .testTarget(
            name: "PulseDaemonCoreTests",
            dependencies: ["ProductIdentity", "PulseDaemonCore"]
        ),
        .testTarget(
            name: "pulseTests",
            dependencies: ["ProductIdentity", "pulse"]
        )
    ]
)
