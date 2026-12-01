// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "EasyDisplaySwitcher",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/S4kr0s/EasyKit.git", from: "1.0.0")],
    targets: [
        .executableTarget(
            name: "EasyDisplaySwitcher",
            dependencies: ["EasyKit", .product(name: "EasyUpdater", package: "EasyKit")],
            path: "Sources/DisplaySwitcher",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("Carbon")]
        ),
        .testTarget(
            name: "EasyDisplaySwitcherTests",
            dependencies: ["EasyDisplaySwitcher", "EasyKit"],
            path: "Tests/EasyDisplaySwitcherTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
