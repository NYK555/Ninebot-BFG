// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NinebotBFG",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "BFGCore", targets: ["BFGCore"]),
        .executable(name: "bfgdemo", targets: ["bfgdemo"]),
    ],
    targets: [
        .target(
            name: "BFGCore",
            dependencies: []
        ),
        .target(
            name: "BFGSimulator",
            dependencies: ["BFGCore"]
        ),
        .executableTarget(
            name: "bfgdemo",
            dependencies: ["BFGCore", "BFGSimulator"]
        ),
        .testTarget(
            name: "BFGCoreTests",
            dependencies: ["BFGCore", "BFGSimulator"]
        ),
    ]
)
