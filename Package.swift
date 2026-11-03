// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "brother-macos",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "BrotherScanKit", targets: ["BrotherScanKit"]),
        .executable(name: "brscan", targets: ["brscan"]),
        .executable(name: "BrotherICA", targets: ["BrotherICA"]),
    ],
    targets: [
        .target(name: "BrotherScanKit"),
        .executableTarget(name: "brscan", dependencies: ["BrotherScanKit"]),
        .target(
            name: "CBrotherICA",
            cSettings: [.unsafeFlags(["-fobjc-arc"])],
            linkerSettings: [.linkedFramework("ICADevices"), .linkedFramework("Foundation")]
        ),
        .executableTarget(name: "BrotherICA", dependencies: ["BrotherScanKit", "CBrotherICA"]),
        .testTarget(name: "BrotherScanKitTests", dependencies: ["BrotherScanKit"]),
    ]
)
