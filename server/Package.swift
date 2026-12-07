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
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.0.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.0.0"),
        // Already in the dependency graph (through swift-nio-ssl); declared
        // directly because step 4 walks the CMS structure of
        // embedded.mobileprovision with SwiftASN1 and reads the embedded
        // certificates with X509 (see docs/design/api/api.md).
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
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
        // Raw DEFLATE decompression for ZIP entries and CgBI PNG data.
        // puff is zlib's reference inflate (contrib/puff, zlib license,
        // see LICENSE.txt in the target directory). It is small and easy
        // to audit, which matters more here than speed: the inputs are
        // small metadata files (plists, profiles, icons), never builds.
        .target(name: "CInflate"),
        .executableTarget(
            name: "App",
            dependencies: [
                "CArgon2",
                "CInflate",
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "SQLiteNIO", package: "sqlite-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ],
            resources: [
                // The 512x512 fallback image shown when a release has no
                // extracted icon (docs/design/api/api.md). Generated for
                // this repository; no third-party artwork.
                .copy("Resources/fallback-icon.png"),
                // The Web UI shell (step 6): static HTML/CSS/JS
                // resources that render every screen from the JSON
                // APIs. Script and style are separate files so the
                // CSP needs no 'unsafe-inline'.
                .copy("Resources/web-ui.html"),
                .copy("Resources/web-ui.css"),
                .copy("Resources/web-ui.js"),
                .copy("Resources/web-ui-qr.js"),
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
