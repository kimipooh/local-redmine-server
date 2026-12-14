// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalRedmineServer",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LocalWebCore", targets: ["LocalWebCore"]),
        .executable(name: "localredmine", targets: ["localredmine"]),
        .executable(name: "LocalRedmineServer", targets: ["LocalRedmineServer"]),
    ],
    targets: [
        .target(name: "CLocalWeb"),
        .target(name: "LocalWebCore", dependencies: ["CLocalWeb"],
                resources: [.process("Resources")]),
        .executableTarget(name: "localredmine", dependencies: ["LocalWebCore"], path: "Sources/localweb"),
        .executableTarget(name: "LocalRedmineServer", dependencies: ["LocalWebCore"], path: "Sources/LocalWebStack",
                          resources: [.process("Resources")]),
        .testTarget(name: "LocalWebCoreTests", dependencies: ["LocalWebCore", "localredmine", "LocalRedmineServer"]),
        .testTarget(name: "LocalWebStackTests", dependencies: ["LocalRedmineServer"], path: "Tests/LocalWebStackTests"),
    ]
)
