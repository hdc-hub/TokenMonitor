// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TokenMonitor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TokenMonitor", targets: ["TokenMonitor"])
    ],
    targets: [
        .executableTarget(
            name: "TokenMonitor",
            path: "Sources/TokenMonitor"
        ),
        .testTarget(
            name: "TokenMonitorTests",
            dependencies: ["TokenMonitor"],
            path: "Tests/TokenMonitorTests"
        )
    ]
)
