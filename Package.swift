// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EC2Bar",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EC2BarCore", targets: ["EC2BarCore"]),
        .executable(name: "EC2Bar", targets: ["EC2Bar"]),
    ],
    targets: [
        .target(
            name: "EC2BarCore",
            path: "Sources/EC2BarCore"
        ),
        .executableTarget(
            name: "EC2Bar",
            dependencies: ["EC2BarCore"],
            path: "Sources/EC2Bar"
        ),
        .testTarget(
            name: "EC2BarTests",
            dependencies: ["EC2BarCore"],
            path: "Tests/EC2BarTests"
        ),
    ]
)
