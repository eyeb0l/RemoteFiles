// swift-tools-version: 6.0
// The runner copies this manifest into .build/avalanche. Keep the main package,
// CI test discovery, build mirrors and the app independent of these probes.
import PackageDescription

let package = Package(
    name: "RemoteFilesBenchmarks",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "RemoteFiles", path: "../.."),
        .package(path: "../../Vendor/Citadel"),
        .package(path: "../../Vendor/swift-nio-ssh")
    ],
    targets: [
        .testTarget(name: "AvalancheBenchmarks", dependencies: [
            .product(name: "RemoteFilesCore", package: "RemoteFiles"),
            .product(name: "Citadel", package: "Citadel"),
            .product(name: "NIOSSH", package: "swift-nio-ssh")
        ])
    ],
    swiftLanguageModes: [.v5]
)
