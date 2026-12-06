// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ota-box-server",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ota-box", targets: ["App"])
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        .package(url: "https://github.com/vapor/sqlite-nio.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.0.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.0.0"),
    ],
    targets: [
        // Argon2id for password hashing: the PHC reference implementation,
        // vendored because there is no libsodium binding for Swift on Linux
        // that works without installing system packages (see
        // docs/design/security.md). Sources are the 20190702 release of
        // https://github.com/P-H-C/phc-winner-argon2 (CC0 / Apache-2.0,
        // see LICENSE.txt in the target directory). Only the portable
        // reference fill function (ref.c) is compiled.
        .target(
            name: "CArgon2",
            cSettings: [
                .unsafeFlags(["-O2"])
            ]
        ),
        .executableTarget(
            name: "App",
            dependencies: [
                "CArgon2",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "SQLiteNIO", package: "sqlite-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ]
        ),
        .testTarget(
            name: "AppTests",
            dependencies: [
                "App",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ]
        ),
    ]
)
