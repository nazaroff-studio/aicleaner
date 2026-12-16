// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AICleaner",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "aiclean", targets: ["aiclean"]),
        .executable(name: "AICleaner", targets: ["AICleanerApp"]),
    ],
    targets: [
        .target(name: "AICleanerCore"),
        .executableTarget(name: "aiclean", dependencies: ["AICleanerCore"]),
        .executableTarget(name: "AICleanerApp", dependencies: ["AICleanerCore"]),
        .testTarget(name: "AICleanerCoreTests", dependencies: ["AICleanerCore"]),
    ]
)
