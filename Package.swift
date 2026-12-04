// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacControlHost",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacControlHost", targets: ["MacControlApp"]),
        .executable(name: "SmartSleepHelper", targets: ["SmartSleepHelper"]),
        .executable(name: "BatteryCareHelper", targets: ["BatteryCareHelper"]),
    ],
    targets: [
        .target(name: "MacControlCore"),
        .target(name: "ControlSupport"),
        .target(name: "SmartSleepKit"),
        .target(name: "BatteryCareCore"),
        .executableTarget(name: "SmartSleepHelper", dependencies: ["SmartSleepKit", "ControlSupport"]),
        .executableTarget(name: "BatteryCareHelper", dependencies: ["BatteryCareCore", "ControlSupport"]),
        .executableTarget(name: "MacControlApp", dependencies: ["MacControlCore", "SmartSleepKit", "BatteryCareCore", "ControlSupport"]),
        .testTarget(name: "SmartSleepKitTests", dependencies: ["SmartSleepKit"]),
        .testTarget(name: "BatteryCareCoreTests", dependencies: ["BatteryCareCore"]),
        .testTarget(name: "MacControlCoreTests", dependencies: ["MacControlCore"]),
        .testTarget(name: "MacControlAppTests", dependencies: ["MacControlApp", "MacControlCore", "ControlSupport", "SmartSleepKit", "BatteryCareCore"]),
    ]
)
