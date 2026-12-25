// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "agentbuild",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "agentbuild", targets: ["AgentBuildCLI"]),
        .library(name: "AgentBuildCore", targets: ["AgentBuildCore"]),
        .library(name: "AgentBuildCLISupport", targets: ["AgentBuildCLISupport"]),
    ],
    dependencies: [
        .package(url: "git@github.com:janodev/agentlease.git", revision: "06ba688688408cddf196c3f03481932d95bacd13"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.0"),
    ],
    targets: [
        .target(name: "AgentBuildCore", dependencies: [
            .product(name: "AgentLeaseCore", package: "agentlease"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "AgentBuildCLISupport", dependencies: [
            "AgentBuildCore", .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .target(name: "AgentBuildTestSupport", dependencies: [
            "AgentBuildCore", .product(name: "AgentLeaseCore", package: "agentlease"),
        ], path: "Tests/Support"),
        .executableTarget(name: "AgentBuildCLI", dependencies: [
            "AgentBuildCore", "AgentBuildCLISupport",
            .product(name: "AgentLeaseCore", package: "agentlease"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "AgentBuildCoreTests", dependencies: [
            "AgentBuildCore", "AgentBuildTestSupport",
            .product(name: "AgentLeaseCore", package: "agentlease"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
