// swift-tools-version: 6.0
import PackageDescription

// scripts/test-openssh.sh sets this for a run against a pinned OpenSSH. Only then do the tests that need one compile,
// so an ordinary run and CI have no such tests to skip.
let openSSHSuite = !(Context.environment["REMOTEFILES_OPENSSH_SUITE"] ?? "").isEmpty

let package = Package(
    name: "RemoteFiles",
    platforms: [.iOS("27.0"), .macOS(.v15)],
    products: [
        .library(name: "RemoteFilesCore", targets: ["RemoteFilesCore"]),
        .library(name: "RemoteFilesUI", targets: ["RemoteFilesUI"])
    ],
    dependencies: [
        .package(path: "Vendor/Citadel"),
        .package(path: "Vendor/Textual"),
        .package(path: "Vendor/swift-nio-ssh"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        // Below 5.3.0, which hides `CCryptoBoringSSL` from Citadel. See Vendor/Citadel/UPSTREAM.md.
        .package(url: "https://github.com/apple/swift-crypto.git", "5.1.1"..<"5.3.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.7.0")
    ],
    targets: [
        .target(name: "RemoteFilesCore", dependencies: [
            .product(name: "Citadel", package: "Citadel"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "SwiftASN1", package: "swift-asn1")
        ], resources: [.process("Resources")]),
        .target(name: "RemoteFilesUI", dependencies: ["RemoteFilesCore", .product(name: "Textual", package: "textual")]),
        .testTarget(name: "RemoteFilesCoreTests", dependencies: ["RemoteFilesCore", "RemoteFilesUI"], path: openSSHSuite ? "Tests" : nil,
                    sources: openSSHSuite ? ["RemoteFilesCoreTests", "OpenSSHSuiteAcceptance"] : nil)
    ],
    swiftLanguageModes: [.v5]
)
