// swift-tools-version: 6.0

import PackageDescription

let packageRoot = #filePath
    .split(separator: "/", omittingEmptySubsequences: false)
    .dropLast()
    .joined(separator: "/")
let infoPlistPath = "\(packageRoot)/Sources/CedarCLI/Info.plist"

let package = Package(
    name: "cedar-cli",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "cedar", targets: ["CedarCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/zhang-hongshen/ModelCraftKit.git", from: "0.3.1"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", from: "3.32.3"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    ],
    targets: [
        .executableTarget(
            name: "CedarCLI",
            dependencies: [
                .product(name: "ModelCraftKit", package: "ModelCraftKit"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            exclude: ["Info.plist"],
            linkerSettings: [
                // Keep macOS 15 launch compatibility when built with newer SDKs.
                .unsafeFlags([
                    "-Xlinker", "-weak_framework", "-Xlinker", "FoundationModels",
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", infoPlistPath,
                ]),
            ]
        ),
    ]
)
