// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EC2Bar",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EC2BarCore", targets: ["EC2BarCore"]),
        .library(name: "EC2BarCLICore", targets: ["EC2BarCLICore"]),
        .executable(name: "EC2Bar", targets: ["EC2Bar"]),
        .executable(name: "ec2bar-cli", targets: ["ec2bar-cli"]),
    ],
    targets: [
        .target(
            name: "EC2BarCore",
            path: "Sources/EC2BarCore"
        ),
        .target(
            name: "EC2BarCLICore",
            dependencies: ["EC2BarCore"],
            path: "Sources/EC2BarCLICore"
        ),
        .executableTarget(
            name: "EC2Bar",
            dependencies: ["EC2BarCore"],
            path: "Sources/EC2Bar"
        ),
        .executableTarget(
            name: "ec2bar-cli",
            dependencies: ["EC2BarCLICore", "EC2BarCore"],
            path: "Sources/ec2bar-cli"
        ),
        .testTarget(
            name: "EC2BarTests",
            dependencies: ["EC2BarCore", "EC2BarCLICore"],
            path: "Tests/EC2BarTests"
        ),
    ]
)
